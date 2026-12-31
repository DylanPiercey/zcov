---
"zcov": patch
---

Reports are written about four times faster for runs that load the same script again and again, as a test runner opening a page per test does: where each statement, function and branch lands is now worked out once per script rather than once per load. A minified file takes hundredths of a second where it took seconds, since finding a column no longer walks its line. A source map naming a column its line does not have no longer makes every mapping after it read as never run.
