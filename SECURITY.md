# Security

To report a vulnerability, use **Security → Report a vulnerability** on this repository rather than a public issue. Include steps to reproduce it and what it affects.

Suto scripts are not sandboxed: they can read and write files, run programs and use the network. Only run scripts you trust. Memory-safety bugs that a script can trigger in the interpreter are in scope.
