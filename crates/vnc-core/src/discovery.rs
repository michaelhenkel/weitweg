//! Bounded UPnP RemoteUIServer discovery. Metadata is untrusted, contains no
//! credentials, and never changes router configuration or starts a connection.

use std::{
    collections::BTreeSet,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::Duration,
};

use reqwest::{Client, Response, redirect::Policy};
use tokio::{
    net::UdpSocket,
    time::{Instant, sleep_until, timeout},
};
use url::Url;

use crate::error::Error;

const SERVICE: &str = "urn:schemas-upnp-org:service:RemoteUIServer:1";
const MAX_DOCUMENT: usize = 256 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Computer {
    pub name: String,
    pub host: String,
    pub port: u16,
}

/// One user-initiated search. Dropping the future cancels sockets and requests.
/// Publish each verified endpoint immediately. A later probe cannot erase a match.
pub async fn search(found: impl FnMut(Computer)) -> Result<(), Error> {
    let end = Instant::now() + Duration::from_secs(8);
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).await?;
    socket.set_multicast_ttl_v4(2)?;
    let message = format!(
        "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: {SERVICE}\r\n\r\n"
    );
    timeout(
        Duration::from_secs(2),
        socket.send_to(
            message.as_bytes(),
            (Ipv4Addr::new(239, 255, 255, 250), 1900),
        ),
    )
    .await
    .map_err(|_| Error::Timeout)??;
    let deadline = Instant::now() + Duration::from_secs(3);
    let client = Client::builder()
        .use_preconfigured_tls((*crate::config::tls_config(&[])?).clone())
        .redirect(Policy::none())
        .no_proxy()
        .timeout(Duration::from_secs(2))
        .build()
        .map_err(|_| Error::Discovery)?;
    collect(&socket, &client, deadline, end, found).await
}

async fn collect(
    socket: &UdpSocket,
    client: &Client,
    deadline: Instant,
    end: Instant,
    mut found: impl FnMut(Computer),
) -> Result<(), Error> {
    use futures_util::{StreamExt, stream::FuturesUnordered};
    let mut seen = BTreeSet::new();
    let mut results = SearchResults::default();
    let mut probes = FuturesUnordered::new();
    let mut bytes = [0; 8192];
    let mut collecting = true;
    loop {
        tokio::select! {
            () = sleep_until(end) => { results.failure = Some(Error::Timeout); break; }
            () = sleep_until(deadline), if collecting => collecting = false,
            received = socket.recv_from(&mut bytes), if collecting => {
                let (length, peer) = match received {
                    Ok(value) => value,
                    Err(error) => {
                        results.failure = Some(error.into());
                        collecting = false;
                        if probes.is_empty() { break; }
                        continue;
                    }
                };
                if let Ok(url) = location(&bytes[..length], peer) && seen.insert(url.to_string()) {
                    probes.push(async move { inspect(client, &url, peer.ip()).await });
                    collecting = seen.len() < 32;
                }
            }
            Some(result) = probes.next(), if !probes.is_empty() => {
                if results.publish(result, &mut found) { break; }
            }
        }
        if !collecting && probes.is_empty() {
            break;
        }
    }
    results.finish()
}

#[derive(Default)]
struct SearchResults {
    endpoints: BTreeSet<(String, u16)>,
    failure: Option<Error>,
}

impl SearchResults {
    fn publish(
        &mut self,
        result: Result<Vec<Computer>, Error>,
        found: &mut impl FnMut(Computer),
    ) -> bool {
        match result {
            Ok(computers) => {
                for computer in computers {
                    if self
                        .endpoints
                        .insert((computer.host.clone(), computer.port))
                    {
                        found(computer);
                        if self.endpoints.len() == 64 {
                            return true;
                        }
                    }
                }
            }
            Err(error) => self.failure = Some(error),
        }
        false
    }

    fn finish(self) -> Result<(), Error> {
        if self.endpoints.is_empty()
            && let Some(error) = self.failure
        {
            return Err(error);
        }
        Ok(())
    }
}

fn location(data: &[u8], peer: SocketAddr) -> Result<Url, Error> {
    let text = std::str::from_utf8(data).map_err(|_| Error::Discovery)?;
    let mut lines = text.split("\r\n");
    if lines.next() != Some("HTTP/1.1 200 OK") {
        return Err(Error::Discovery);
    }
    let mut location = None;
    let mut service = None;
    for line in lines {
        if let Some((key, value)) = line.split_once(':') {
            if key.eq_ignore_ascii_case("location") {
                if location.is_some() {
                    return Err(Error::Discovery);
                }
                location = Some(Url::parse(value.trim()).map_err(|_| Error::Discovery)?);
            }
            if key.eq_ignore_ascii_case("st") && service.replace(value.trim()).is_some() {
                return Err(Error::Discovery);
            }
        }
    }
    if service != Some(SERVICE) {
        return Err(Error::Discovery);
    }
    let url = location.ok_or(Error::Discovery)?;
    validate_location(&url, peer.ip())?;
    Ok(url)
}

fn validate_location(url: &Url, peer: IpAddr) -> Result<(), Error> {
    let local = match peer {
        IpAddr::V4(ip) => ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_unique_local() || ip.is_unicast_link_local(),
    };
    if !local
        || !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url
            .host_str()
            .and_then(|host| host.trim_matches(['[', ']']).parse::<IpAddr>().ok())
            != Some(peer)
    {
        return Err(Error::Discovery);
    }
    Ok(())
}

async fn body(mut response: Response) -> Result<String, Error> {
    if !response.status().is_success()
        || response
            .content_length()
            .is_some_and(|length| length > MAX_DOCUMENT as u64)
    {
        return Err(Error::Discovery);
    }
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| Error::Discovery)? {
        if data.len() + chunk.len() > MAX_DOCUMENT {
            return Err(Error::Limit);
        }
        data.extend_from_slice(&chunk);
    }
    String::from_utf8(data).map_err(|_| Error::Discovery)
}

async fn inspect(client: &Client, location: &Url, peer: IpAddr) -> Result<Vec<Computer>, Error> {
    let xml = body(
        client
            .get(location.clone())
            .send()
            .await
            .map_err(|_| Error::Discovery)?,
    )
    .await?;
    let control = {
        let document = roxmltree::Document::parse(&xml).map_err(|_| Error::Discovery)?;
        let service = document
            .descendants()
            .find(|node| {
                node.has_tag_name("service")
                    && node.children().any(|child| {
                        child.has_tag_name("serviceType") && child.text() == Some(SERVICE)
                    })
            })
            .ok_or(Error::Discovery)?;
        let path = service
            .children()
            .find(|node| node.has_tag_name("controlURL"))
            .and_then(|node| node.text())
            .ok_or(Error::Discovery)?;
        location.join(path).map_err(|_| Error::Discovery)?
    };
    validate_location(&control, peer)?;
    if control.origin() != location.origin() {
        return Err(Error::Discovery);
    }
    let envelope = format!(
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:GetCompatibleUIs xmlns:u=\"{SERVICE}\"><InputDeviceProfile></InputDeviceProfile><UIFilter></UIFilter></u:GetCompatibleUIs></s:Body></s:Envelope>"
    );
    let response = client
        .post(control)
        .header("Content-Type", "text/xml; charset=\"utf-8\"")
        .header("SOAPAction", format!("\"{SERVICE}#GetCompatibleUIs\""))
        .body(envelope)
        .send()
        .await
        .map_err(|_| Error::Discovery)?;
    let response = body(response).await?;
    parse_listing(&response, peer)
}

fn parse_listing(response: &str, peer: IpAddr) -> Result<Vec<Computer>, Error> {
    let soap = roxmltree::Document::parse(response).map_err(|_| Error::Discovery)?;
    let listing = soap
        .descendants()
        .find(|node| node.has_tag_name("UIListing"))
        .and_then(|node| node.text())
        .ok_or(Error::Discovery)?;
    if listing.is_empty() {
        return Ok(Vec::new());
    }
    let document = roxmltree::Document::parse(listing).map_err(|_| Error::Discovery)?;
    let mut computers = Vec::new();
    for ui in document
        .descendants()
        .filter(|node| node.has_tag_name("ui"))
    {
        let name = ui
            .children()
            .find(|node| node.has_tag_name("name"))
            .and_then(|node| node.text())
            .unwrap_or("Computer");
        for protocol in ui
            .descendants()
            .filter(|node| node.has_tag_name("protocol"))
        {
            if !protocol
                .children()
                .any(|node| node.has_tag_name("shortName") && node.text() == Some("VNC"))
            {
                continue;
            }
            for uri in protocol.children().filter(|node| node.has_tag_name("uri")) {
                let Ok(url) = Url::parse(uri.text().unwrap_or_default()) else {
                    continue;
                };
                if url.scheme() != "vnc" || !url.username().is_empty() || url.password().is_some() {
                    continue;
                }
                let Some(host) = url.host_str() else {
                    continue;
                };
                let host = host.trim_matches(['[', ']']);
                if host.parse::<IpAddr>().ok() != Some(peer) || url.port() == Some(0) {
                    continue;
                }
                computers.push(Computer {
                    name: name.chars().filter(|c| !c.is_control()).take(128).collect(),
                    host: host.trim_matches(['[', ']']).to_owned(),
                    port: url.port().unwrap_or(5900),
                });
                if computers.len() == 64 {
                    return Ok(computers);
                }
            }
        }
    }
    Ok(computers)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publishes_once_and_retains_success_when_another_probe_times_out() -> Result<(), Error> {
        let computer = Computer {
            name: "Office".into(),
            host: "office.local".into(),
            port: 5900,
        };
        let mut published = Vec::new();
        let mut results = SearchResults::default();
        results.publish(Ok(vec![computer.clone(), computer.clone()]), &mut |value| {
            published.push(value)
        });
        assert_eq!(published, vec![computer]);
        results.publish(Err(Error::Timeout), &mut |_| unreachable!());
        results.finish()?;
        let mut empty = SearchResults::default();
        empty.publish(Err(Error::Timeout), &mut |_| unreachable!());
        assert!(matches!(empty.finish(), Err(Error::Timeout)));
        Ok(())
    }

    #[test]
    fn rejects_discovery_redirects_and_embedded_credentials()
    -> Result<(), Box<dyn std::error::Error>> {
        let peer = "192.168.1.2".parse()?;
        assert!(validate_location(&Url::parse("http://192.168.1.3/device.xml")?, peer).is_err());
        assert!(
            validate_location(&Url::parse("http://user@192.168.1.2/device.xml")?, peer).is_err()
        );
        assert!(validate_location(&Url::parse("http://192.168.1.2/device.xml")?, peer).is_ok());
        Ok(())
    }

    #[test]
    fn ssdp_requires_one_matching_service_and_one_location()
    -> Result<(), Box<dyn std::error::Error>> {
        let peer = "192.168.1.2:1900".parse()?;
        let url = "LOCATION: http://192.168.1.2/device.xml";
        assert!(location(b"HTTP/1.1 404 Not Found\r\n", peer).is_err());
        assert!(location(&[0xff], peer).is_err());
        for headers in [
            url.to_owned(),
            format!("ST: other\r\n{url}"),
            format!("ST: {SERVICE}\r\n{url}\r\n{url}"),
            format!("ST: other\r\nST: {SERVICE}\r\n{url}"),
        ] {
            assert!(
                location(
                    format!("HTTP/1.1 200 OK\r\n{headers}\r\n\r\n").as_bytes(),
                    peer
                )
                .is_err()
            );
        }
        Ok(())
    }

    #[test]
    fn reads_vnc_ui_listing() -> Result<(), Error> {
        let xml = "<Envelope><UIListing>&lt;uilist&gt;&lt;ui&gt;&lt;name&gt;Office&lt;/name&gt;&lt;protocol&gt;&lt;shortName&gt;VNC&lt;/shortName&gt;&lt;uri&gt;vnc://office.local:5901&lt;/uri&gt;&lt;/protocol&gt;&lt;/ui&gt;&lt;/uilist&gt;</UIListing></Envelope>";
        let peer = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 2));
        assert!(parse_listing(xml, peer)?.is_empty());
        let xml = xml.replace("office.local", &peer.to_string());
        let found = parse_listing(&xml, peer)?;
        assert_eq!(
            found,
            [Computer {
                name: "Office".into(),
                host: peer.to_string(),
                port: 5901
            }]
        );
        Ok(())
    }
}
