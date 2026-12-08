# Compatibility

`xyz-axi` is an independent offline SwiftPM executable. It has no Node.js runtime dependency. SwiftPM declares macOS 14 or later; see the validation record for the system actually tested. `xyz-export` retains its own interface and security boundaries. The AXI executable does not initialize its account provider, access Keychain, or use the network. It reads only explicitly provided local transcript and history export files. Other operating systems have not been validated.

The output baseline is TOON specification 4.4.0. JSON represents the same values. Version flags print only the version, irrespective of output format. Invalid or ambiguous `--format` values use TOON for the validation error. All other invalid arguments produce a validation error and exit 2; success exits 0, and local input or output failures and partial or unknown history coverage exit 1. A closed stdout pipe is treated as a normal termination.
