# Weitweg

Follow the [coding rules](docs/coding-style.md) for every change. Record the affected rules and the validation performed in [the review log](docs/review.md).

Keep credentials and pinned identities in Keychain. Never publish credentials, private keys, signing profiles, or personal device and network identifiers. Preserve the installed bundle identifier and stored-profile keys across app updates.

Use the Rust workspace for transport and protocol behavior. Keep platform UI, rendering and audio in the iOS target. Change the UniFFI source and regenerate its bindings. Edit the XcodeGen specification for build changes.

Run workspace formatting, Clippy with warnings denied, the Rust tests and the applicable iOS builds and tests. State which checks ran on hardware and which ran in the simulator.
