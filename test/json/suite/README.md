# JSONTestSuite parsing cases

Copied unchanged from https://github.com/nst/JSONTestSuite (`test_parsing/`,
commit 1ef36fa), MIT licence in `LICENSE` (Copyright (c) 2016 Nicolas Seriot).

- `y_*.json` must parse.
- `n_*.json` must be rejected.
- `i_*.json` are left to the implementation: either is fine, but a crash is not.

`test/json/suite.lox` runs them all through `lib/json.lox`.

Files are read with `readFile`, which decodes text to UTF-8 (a UTF-8 BOM is
dropped, a UTF-16 BOM is decoded, invalid UTF-8 is read as Windows-1252), so
the invalid-UTF-8 cases reach the parser already decoded.
