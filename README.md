<img align="right" src="app/Resources/AmarLogo.svg" width="112" alt="Amar Micro Inc.">
<img src="docs/icon.png" width="96" alt="">

# DirStatMac

DirStatMac shows what fills a Mac's disk, in the style of
[WinDirStat](https://windirstat.net). It is free, and it needs macOS 27 or
later on a Mac with Apple silicon.

**Ready-built versions, signed and checked by Apple, are at
[apps.amar.com/dirstatmac](https://apps.amar.com/dirstatmac/).** You do not need to
build anything to use the app.

![The DirStatMac window: folders by size, file types, and a map of colored rectangles](docs/files.png)

## What it shows

- **Files.** A list of folders by size, a list of file types and a shaded map
  of every file, all visible together. A selection in one is shown in all three.
- **Disk.** The space no folder accounts for: local Time Machine snapshots,
  disk images such as Xcode simulators, macOS's other volumes, free space, and
  the folders the scan could not read. The figures add up to the whole disk.
- **Before You Delete.** What moving something to the Trash could affect, read
  before you do it. The app never deletes anything permanently.

<img src="docs/disk.png" width="520" alt="The Disk page: files, snapshots, unaccounted space, other volumes and free space, each with its size">

Something unknown is shown as unknown, never as zero. The app reads names and
sizes, never the contents of files, and it sends nothing anywhere.

## This repository

It holds what it takes to build every published version, one commit and one tag
for each.
Development happens elsewhere, so there is no history between versions here.
Ready-built, signed versions and their updates come from
[apps.amar.com/dirstatmac](https://apps.amar.com/dirstatmac/), not from here.

## Build it yourself

You need the Command Line Tools for Xcode.

```
make test    # run the tests
make dev     # build the app into Development and open it
```

A build of your own has no update command and is signed for your Mac only.

## More

- [Changes](CHANGELOG.md) in each version
- [Credits and license](NOTICE.md)

## License

GPL-3.0-or-later, like WinDirStat. See [LICENSE](LICENSE).

DirStatMac is based on WinDirStat, © WinDirStat Team. It is a separate
project. The WinDirStat Team did not make it and does not endorse it.

## Amar Micro Inc.

DirStatMac is made and published by Amar Micro Inc.

- [DirStatMac](https://apps.amar.com/dirstatmac/): the download page, with the signed app and its updates
- [apps.amar.com](https://apps.amar.com/): all apps by Amar Micro Inc.

The Amar name and logo and the DirStatMac icon belong to Amar Micro Inc.

© 2026 Amar Micro Inc.
