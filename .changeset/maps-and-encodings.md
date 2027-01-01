---
"zcov": patch
---

Counts now land on the right code in more cases. A source map kept in a folder of its own is found, even when its URL is percent-encoded or an absolute path, and finds its sources from there. A function nobody called in minified code no longer marks the rest of the file as never run. A branch that is a function, such as `x ? () => 1 : 0`, counts how often it was taken, not how often the function was called, and so does an empty side of an `if`, as in `if (x) ; else y()`. A file that is not valid UTF-8, or a module that opens with a byte order mark, is matched to its own counts.
