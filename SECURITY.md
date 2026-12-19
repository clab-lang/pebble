# Security

Report vulnerabilities privately through GitHub Security Advisories once the repository is published. Do not include credentials or sensitive source in reports.

The service binds to loopback and requires a randomly generated session token. Treat the token and local state as sensitive. Model output is untrusted. Workspace edits require explicit authorization and verification commands run through Bubblewrap. Keep model servers and dependencies updated. Do not expose the API to a network.
