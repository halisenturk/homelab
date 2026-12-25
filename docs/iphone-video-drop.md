# From an iPhone to the editing computer, without losing quality

**The need, in one sentence:** many videos from a phone that is not mine, in original quality, with nothing to install, no account and no manual.

```mermaid
flowchart LR
  P["iPhone<br/>a shortcut, several videos"] --> T["Encrypted tunnel<br/>secret code required"]
  T --> C["Small receiving page<br/>locked-down container"]
  C --> F["One folder per day"]
  F --> W["Network drive<br/>on the editing computer"]
```

The person who films taps an icon and picks the videos. The shortcut sends them one by one and writes a clear result for each: *arrived*,
*was already there* or *send again*. After a lost connection everything can simply be sent again, because known files are recognised and skipped.

## The phone converts without saying so

The same file, sent from the same phone in three ways:

| Way | Format received | Size | Result |
|---|---|---|---|
| Web page | H.264 | 97.4 MB | converted by the iPhone |
| Photos app, then Share | H.264 | 97.4 MB | converted by the iPhone |
| **The shortcut's own picker** | **HEVC** | **92.0 MB** | **original** |

Only the third way delivers the original, so it is the only one offered.

## A page on the internet, built as if it will be attacked

- nothing is accepted without the right code;
- with the code you can only **drop** files: no list, no download, no delete;
- the [container](../stacks/upload-page) knows two folders: its own code, read-only, and the place where videos arrive;
- limited memory and processes, every privilege removed;
- no new file when the disk is almost full.

It did not start like that. The first version ran as a plain service that could read my whole home folder: keys, passwords, backups.
Nothing happened, but an audit asked the question, and the next day it moved into a container.
*For something open to the world, ask "what do I lose if it breaks?", not "is it solid?".*

The [code of the page](../stacks/upload-page/app/server.py) is one Python file without dependencies, with [tests](../stacks/upload-page/test_upload.py) for the cases that
hurt: a piece sent twice, a server that stops at the worst moment, the same video under another name, a wrong code, a file name that tries to leave its folder.

Two checks watch it: Docker asks the page itself, Uptime Kuma takes the public road the phone takes. When they disagree, I know whether the
page or the road is broken.
