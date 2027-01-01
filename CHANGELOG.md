# zcov

## 0.1.5

### Patch Changes

- 36e9030: Counts now land on the right code in more cases. A source map kept in a folder of its own is found, even when its URL is percent-encoded or an absolute path, and finds its sources from there. A function nobody called in minified code no longer marks the rest of the file as never run. A branch that is a function, such as `x ? () => 1 : 0`, counts how often it was taken, not how often the function was called, and so does an empty side of an `if`, as in `if (x) ; else y()`. A file that is not valid UTF-8, or a module that opens with a byte order mark, is matched to its own counts.
- 9fb0bfd: Reports are written about four times faster for runs that load the same script again and again, as a test runner opening a page per test does: where each statement, function and branch lands is now worked out once per script rather than once per load. A minified file takes hundredths of a second where it took seconds, since finding a column no longer walks its line. A source map naming a column its line does not have no longer makes every mapping after it read as never run.

## 0.1.4

### Patch Changes

- 8fc21df: A script read straight off disk now anchors the source column for the same file reached through a bundle, so a branch or function that a remap could only approximate is no longer reported twice, once of them never taken.

## 0.1.3

### Patch Changes

- Remapped functions and branches now land on their own source column rather than wherever the source-map segment began, so a function mapped exactly in one bundle and loosely in another is no longer reported as two, one of which never ran.
