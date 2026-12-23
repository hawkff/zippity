# zippity

Zippity lets you browse and manage archives in [Yazi](https://github.com/sxyazi/yazi)
on Linux and macOS. You enter an archive like a folder, search member names, preview
files, and extract a selection without unpacking the rest.

It pairs a Lua plugin for Yazi with a Rust helper. The helper reads and writes archives
through the official [7-Zip](https://www.7-zip.org/) `7zz` executable, and writes RAR
archives through [RARLAB `rar`](https://www.rarlab.com/download.htm) if you install it.

![Yazi with website-backup.zip open as a folder: ~/Downloads on the left, the archive's members in the middle, and a preview of its README.md on the right](screenshots/browse-and-preview.png)

## Contents

- [Formats](#formats)
- [Requirements](#requirements)
  - [macOS](#macos)
  - [Arch Linux](#arch-linux)
  - [Debian](#debian)
  - [Other Linux distributions](#other-linux-distributions)
  - [RAR writer](#rar-writer)
- [Install](#install)
  - [From a release](#from-a-release)
  - [From source](#from-source)
  - [Plugin with ya pkg](#plugin-with-ya-pkg)
  - [Configure Yazi](#configure-yazi)
- [Keys](#keys)
- [Extracting](#extracting)
  - [Damaged archives](#damaged-archives)
  - [Multipart archives](#multipart-archives)
  - [Permissions and times](#permissions-and-times)
  - [Symbolic links](#symbolic-links)
- [Searching](#searching)
- [Previews and large files](#previews-and-large-files)
- [Editing archives](#editing-archives)
- [Creating archives](#creating-archives)
- [Save As](#save-as)
- [Finder tags and icons](#finder-tags-and-icons)
- [Names in older encodings](#names-in-older-encodings)
- [Passwords and private data](#passwords-and-private-data)
- [Limits](#limits)
- [Development](#development)
- [License](#license)

## Formats

| What you can do | Formats |
| --- | --- |
| Browse, search, preview, extract, and verify | ZIP, RAR, 7z, ISO 9660 and UDF images, and tar, plain or compressed with gzip, bzip2, xz, zstd, lzma, compress (`.Z`), or lz4 |
| Open as a one-member archive | gz, bz2, xz, zst, lzma, Z, and lz4 files |
| Browse, preview, extract, and verify, read-only | ar and deb, arj, cab, chm, cpio, lzh, msi, xar and pkg, rpm, wim, exe installers, squashfs, cramfs, dmg, ext, FAT, NTFS, HFS+, APFS, GPT disks, qcow2, VDI, VHD, VHDX, VMDK, and Android sparse images |
| The same through [`unar`](https://theunarchiver.com/command-line), read-only | StuffIt (sit, sitx, sea), Amiga LZX, ACE, ALZip, ARC, and Zoo |
| Open nested archives | Any format above, up to eight levels deep |
| Add, delete, rename, and replace members | Single-volume ZIP, 7z, RAR (with `rar`), and tar, plain or compressed with gzip, bzip2, xz, or zstd (with `zstd`) |
| Create with compression settings, encryption, and split volumes | ZIP, 7z, and RAR (with `rar`) |
| Create with a compression level | tar, plain or compressed with gzip, bzip2, xz, or zstd (with `zstd`), and single gz, bz2, xz, and zst files |
| Save as another format or with another password | Any readable format, into ZIP, 7z, RAR (with `rar`), or tar |
| Read member names in older encodings | Shift-JIS, GBK, Big5, EUC-KR, CP866, Windows-1251, Windows-1252, and CP437 |
| Keep [Finder](https://support.apple.com/guide/mac-help/get-to-know-the-finder-on-your-mac-mchlp2605/mac) tags, label colors, and custom file icons | On macOS, in the layout Finder uses |

Zippity recognizes archives by their content, so a ZIP named `backup.bin` opens, and so
do ZIP-based files such as jar, apk, cbz, and epub. A disk image opens at the file system
inside it, which 7zz reaches through the partition table without copying anything out.
A deb opens at its own level, with its control and data parts as nested archives.

A compressed file that holds a tar opens as that tar. Any other compressed file opens as
an archive with one member, the decompressed file. bzip2, `.Z`, lzma, lz4, and some zstd
files don't record the decompressed size, so Zippity shows that member as 0 bytes and
asks before previewing it. Paste extracts it, up to the free space at the destination.

Browsing never changes an archive. Changes need an edit session and a save, and Discard
leaves the source as it was. Nested archives, existing split sets, and disc images stay
read-only. Zippity reads ISO 9660, Joliet, and UDF images through 7zz without mounting
them. Integrity checks (Alt-t) use the checks each format already has, such as stored
CRCs, and add no checksums of their own.

## Requirements

- [Yazi](https://yazi-rs.github.io/docs/installation) 26.9.1, or the nightly build of
  2026-12-20. Yazi's custom filesystem API is experimental, so other versions need testing
  first.
- The official 7-Zip `7zz` on PATH. The test suite runs against 7-Zip 26.06 and Debian
  13's 7zip 25.01.
- Yazi's usual [preview tools](https://yazi-rs.github.io/docs/installation) for the file
  types you view.
- [Rust](https://www.rust-lang.org/tools/install) stable, if you build the helper from source.

Optional tools add formats and RAR writing:

- RARLAB `rar` creates and edits RAR archives. See [RAR writer](#rar-writer).
- [`lz4`](https://github.com/lz4/lz4) opens lz4 files, which 7zz doesn't read.
- [`zstd`](https://github.com/facebook/zstd) writes tar.zst and zst files. 7zz reads
  zstd but doesn't write it.
- `unar` and `lsar` from [The Unarchiver](https://theunarchiver.com/command-line) open
  StuffIt, Amiga LZX, ACE, ALZip, ARC, and Zoo archives. unar takes passwords only as
  command-line arguments, so Zippity refuses encrypted ones.

Zippity runs only a program named `7zz`. It doesn't support
[p7zip](https://p7zip.sourceforge.net/) or run on Windows.

### macOS

Install Yazi and 7-Zip with [Homebrew](https://brew.sh/):

```sh
brew install yazi sevenzip
```

Homebrew builds `7zz` without the RAR decoder, and so its older `p7zip`. Zippity then lists
RAR archives but can't preview or extract compressed members, and says why. For RAR, install
the official build and put `$HOME/.local/bin` before Homebrew's folder on PATH:

```sh
mkdir -p "$HOME/.local/bin"
curl -fsSL https://github.com/ip7z/7zip/releases/download/26.06/7z2606-mac.tar.xz | tar -xJ -C "$HOME/.local/bin" 7zz
```

Add the optional tools:

```sh
brew install lz4 unar zstd
```

### Arch Linux

```sh
sudo pacman -S --needed yazi 7zip
```

Arch's [`7zip`](https://archlinux.org/packages/extra/x86_64/7zip/) package installs
official 7-Zip as `7z`. Link it as `7zz`:

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$(command -v 7z)" "$HOME/.local/bin/7zz"
```

Add the optional tools. [`rar`](https://aur.archlinux.org/packages/rar) comes from the AUR,
so it needs an AUR helper such as [yay](https://github.com/Jguer/yay):

```sh
sudo pacman -S --needed lz4 unarchiver zstd
yay -S rar
```

### Debian

Install Yazi from [Yazi's APT repository](https://yazi-rs.github.io/docs/installation#apt).
Debian 13's [`7zip`](https://packages.debian.org/trixie/7zip) reads RAR archives with
[`7zip-rar`](https://packages.debian.org/trixie/7zip-rar), which comes from Debian's
non-free component. [Enable non-free](https://wiki.debian.org/SourcesList), then:

```sh
sudo apt install 7zip 7zip-rar
```

Debian's `7zip` installs 7-Zip as `7z`. Link it as `7zz`:

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$(command -v 7z)" "$HOME/.local/bin/7zz"
```

Add the optional tools. [`rar`](https://packages.debian.org/trixie/rar) is in non-free
too:

```sh
sudo apt install lz4 unar rar zstd
```

### Other Linux distributions

Install the official 7-Zip build. On x86_64:

```sh
mkdir -p "$HOME/.local/bin"
curl -fsSL https://github.com/ip7z/7zip/releases/download/26.06/7z2606-linux-x64.tar.xz | tar -xJ -C "$HOME/.local/bin" 7zz
```

Other architectures have their own [official 7-Zip downloads](https://www.7-zip.org/download.html).
Some builds leave out the RAR decoder. This prints a line if yours has it:

```sh
7zz i | grep -E 'D .*Rar5'
```

### RAR writer

Install the [RARLAB command-line release](https://www.rarlab.com/download.htm) yourself
and put `rar` on PATH. Its [license](https://www.rarlab.com/license.htm) has
evaluation-period and paid-use terms. Zippity doesn't bundle RARLAB binaries or licensing
material, and its own MIT license stays as it is.

The Arch and Debian sections above install `rar`. Homebrew disabled its `rar` cask, so on
macOS take RARLAB's build for Apple Silicon:

```sh
mkdir -p "$HOME/.local/bin"
curl -fsSL https://www.rarlab.com/rar/rarmacos-arm64-730.tar.gz | tar -xz -C /tmp
install -m 755 /tmp/rar/rar "$HOME/.local/bin/rar"
```

Without `rar`, you can still browse, preview, extract, and verify RAR archives. Creating
and editing them needs `rar`.

## Install

### From a release

Download the [release](https://github.com/hawkff/zippity/releases) for macOS on
Apple Silicon or Linux on x86_64 or ARM64. Both Linux bundles use static musl
binaries. Each bundle includes the helper, the plugin, example configuration
files, and an `INSTALL.md`.

Download your bundle and `SHA256SUMS` into one folder, then check the download. On macOS,
use [`shasum`](https://perldoc.perl.org/shasum):

```sh
shasum -a256 -c --ignore-missing SHA256SUMS
```

On Linux, use [`sha256sum`](https://www.gnu.org/software/coreutils/manual/html_node/sha2-utilities.html):

```sh
sha256sum -c --ignore-missing SHA256SUMS
```

Extract the bundle and install the helper and the plugin:

```sh
tar -xzf zippity-v*.tar.gz && cd zippity-v*/
mkdir -p "$HOME/.local/bin"
install -m 755 bin/zippity "$HOME/.local/bin/zippity"
config="${YAZI_CONFIG_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/yazi}"
mkdir -p "$config/plugins/zippity.yazi"
cp -R zippity.yazi/. "$config/plugins/zippity.yazi/"
```

Keep `$HOME/.local/bin` on PATH. The macOS binary has an ad-hoc signature and isn't
notarized. If you downloaded the bundle in a browser, macOS quarantines the helper and
[Gatekeeper](https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web)
refuses to run it. Clear the flag with [`xattr`](https://ss64.com/mac/xattr.html):

```sh
xattr -dr com.apple.quarantine "$HOME/.local/bin/zippity"
```

### From source

```sh
git clone https://github.com/hawkff/zippity.git && cd zippity
cargo install --path . --locked
config="${YAZI_CONFIG_HOME:-${XDG_CONFIG_HOME:-$HOME/.config}/yazi}"
mkdir -p "$config/plugins/zippity.yazi"
cp -R zippity.yazi/. "$config/plugins/zippity.yazi/"
```

### Plugin with ya pkg

Yazi's [package manager](https://yazi-rs.github.io/docs/cli#pm) installs the plugin:

```sh
ya pkg add hawkff/zippity:zippity
```

Install the helper from a release bundle or from source as above. `ya pkg upgrade` takes
the plugin from `main`. If Zippity then reports an older helper, install the helper from
the newest release.

### Configure Yazi

Merge the examples into your Yazi configuration and keep your existing rules and
bindings:

- [`examples/vfs.toml`](examples/vfs.toml) registers the archive filesystem.
- [`examples/yazi.toml`](examples/yazi.toml) lets Zippity detect, preview, and describe
  archive members.
- [`examples/keymap.toml`](examples/keymap.toml) adds the [keys](#keys).

Restart Yazi afterwards. Install the helper and the plugin from the same release or
commit. The plugin sends requests that older helpers reject, and it tells you when the
helper on PATH is too old. Zippity has no other interface and no system-wide service.

Zippity needs no `setup()` call. Add one to Yazi's `init.lua` to change a default:

```lua
require("zippity"):setup {
	preview_limit = 64, -- MiB a member may have before a preview asks; 32 without it
	listing_timeout = 300, -- seconds a listing may take; 60 without it
	names = "shift_jis", -- how to read member names that are not UTF-8
}
```

Leave out the options you don't need. After `setup()`, Zippity also keeps what you choose
in the archive actions menu and the creation dialog across restarts: the metadata and
damaged-copy options, the last format, and each format's compression settings.

## Keys

| Key | Action |
| --- | --- |
| `l` or Right | Enter a folder or an archive. Open a nested archive, or preview any other member. |
| `h` or Left | Leave a folder, or return from a nested archive. |
| `L` | Inside an archive, turn automatic previews on or off. Elsewhere, go forward in Yazi's history. |
| Alt-p | Preview the hovered member. A nested archive previews as its listing. |
| Tab | Show what the archive holds for the hovered member: sizes, checksum, and metadata. Tab is Yazi's own key for file properties. |
| Alt-f | Search member paths across the whole archive. |
| Alt-g | Search for text inside the archive's files. |
| Alt-t | Verify the archive's integrity. |
| Alt-c | Cancel a running extraction, save, creation, search, or integrity check. |
| Alt-a | Open the archive actions menu. |
| `y`, then `p` | Extract the copied members into the current local folder without overwriting anything. |
| `P` | Extract and overwrite, replacing each destination only after its member decodes. |
| Alt-x | Extract each selected archive, or the hovered one, beside itself. |
| Alt-o | Extract each selected archive, or the hovered one, into a folder you name. |
| Alt-n | Create an archive from the selection. |
| Alt-z | Compress the selection at once with the last settings. |
| Alt-e, Alt-s, Alt-d | Start an edit session, save it, or discard it. |
| Alt-v | Open the hovered member in your editor and stage what you save. |
| Alt-u | Set or replace the archive's password. On a member, set that member's password. |
| Alt-l | Lock the archive, which forgets its passwords and removes Zippity's caches for it and its nested views. |
| `x` | Cut, outside archives only. |
| `q` | Close edit sessions, clean caches, and quit. Quitting inside an archive leaves your shell's directory unchanged. |
| `Q` | Close edit sessions, clean caches, and quit without changing your shell's directory. |

Alt-a opens the archive actions menu:

![The archive actions menu open over website-backup.zip, with keys for search, integrity checks, edit sessions, and Save As](screenshots/archive-actions.png)

## Extracting

Copy members with `y` and press `p` in a local folder. `p` keeps existing files. `P`
overwrites, and replaces each destination only after its member decoded and passed its
checks.

Alt-x extracts whole archives. Select archives, or hover one, and press Alt-x. Each
archive extracts beside itself, wherever you are in Yazi. If an archive has one top-level
member, Alt-x puts that member beside the archive. If it has several, Alt-x puts them in
a new folder named after the archive, such as `photos` for `photos.zip`. Alt-x never
replaces existing files. If a target name exists, it adds `_1`, `_2`, and so on.

Alt-o extracts the same way into a folder you name. The prompt starts with the current
folder. A relative path counts from there, `~` and variables expand, and Zippity makes
the folder if it is missing.

While members are copied, the header shows the share of bytes written, such as
`[EXTRACT 45%]`. Creating, saving, and verifying show `[CREATE]`, `[SAVE]`, or
`[VERIFY]` for as long as they run.

Alt-c cancels a running operation and removes its partial files. If several run, it asks
which one. Members extracted by an earlier step stay, and a cancelled save leaves the archive
as it was.

"Extract members by pattern" in the archive actions menu (Alt-a, then `o`) asks for patterns
such as `*.jpg *.png` and a folder. It extracts the matching files with their folders, from
the archive you are in or from the selected ones. A pattern without a slash matches file
names. One with a slash matches whole paths, as in `docs/*`, where `**` also crosses folders.
`?` stands for one character, and case doesn't matter.

Outside archives, `p`, `P`, and `x` act on ordinary files as they do in Yazi. Copy
archive members and ordinary files separately. Zippity extracts only into local folders,
and `x` refuses archive members.

### Damaged archives

If a member fails to decode, paste and Alt-x still extract the others. Zippity checks
what a failed pass wrote against the CRCs in the archive listing instead of decoding it
again. A damaged solid 7z or RAR stream therefore takes a few extra passes rather than
one per member. The report names the damaged members, and separately the members lost to
damage earlier in their stream. Members without a CRC, as in tar and ISO images, count
only after a pass that finished without errors. If 7zz fails for the whole archive, as
when it runs out of memory, you get that error instead.

The archive actions menu (Alt-a) has an option to keep what 7zz produced for each
damaged member as `<name>.damaged` beside the extracted files. The option is off by
default. These partial copies are private and unverified, and they never replace an
existing file.

### Multipart archives

Keep all volumes of a multipart archive in one folder. Zippity opens these sets:

- RAR sets named `.part01.rar` and up, or `.rar` with `.r00` and up.
- Numbered `.001` sets that 7zz writes.
- [Info-ZIP](https://infozip.sourceforge.net/) spanned sets (`.z01`, `.z02`, and so on, with the last part named `.zip`), from any segment.

A missing or ambiguous volume stops with an error. A numbered file with no first volume
beside it, such as `notes.2024` or `game.x86`, is not an archive volume. A number above 10,000, as in
`backup.zip.20241110`, is part of the name, and the file opens by its content.

### Permissions and times

By default, extracted files get private permissions and the time you extracted them. The
metadata action in the archive actions menu (Alt-a) restores ordinary permission bits and
modification times instead. Zippity never restores ownership, setuid or setgid bits, or
special files. With restoring off, an overwritten file keeps its ordinary access bits.
Preview caches stay private either way.

### Symbolic links

Zippity lists a symbolic link when its target stays inside the archive, and extracts it
as a link when the target also stays inside the destination folder. It leaves out any
other link and reports it. [Limits](#limits) lists what else stays hidden.

## Searching

Alt-f searches member paths. Alt-g searches the data of every member for text and lists each
match as `path:line`, with the line of its first match. Choose one to go to that member.

Lowercase text matches either case of the letters A to Z. Text with an uppercase letter
matches exactly. Zippity compares UTF-8 text as it is stored, so it doesn't look inside
documents that are compressed themselves, such as docx or PDF. A search decodes the whole
archive once and writes nothing to disk. It needs an archive without pending changes, and
doesn't read the formats that go through `unar`.

## Previews and large files

Browsing reads only the archive's listing. Alt-p, or `l` on a file, copies that one
member to a private cache and previews it. Zippity asks first for members larger than 32
MiB, or than the `preview_limit` you set. Opening a nested archive copies only that
inner archive out, then browses it the same way.

Press `L` inside an archive to preview each member as you hover it. Zippity copies only
the hovered member. Members over 32 MiB still need Alt-p or `l`, and a locked member
needs its password from Alt-u first. Press `L` again to stop. Cached previews stay until
Lock (Alt-l) or quit, which also turn automatic previews off. Each nested archive has its
own toggle.

The member cache also keeps the archive's listing, so later previews and extractions in
an unchanged archive skip listing it again.

Press Tab on a member to see what the archive holds for it: size, packed size, CRC-32,
modification time, permissions, and link target. On a folder, Tab counts the files and
folders below it and adds up their sizes. A solid 7z block and a compressed tar pack
their members as one stream, so they show no packed size for a single member.

Tar archives stream through the decompressor and tar reader, so they need no unpacked
copy. To reach a member of a solid 7z or RAR archive or a compressed tar, Zippity may
still have to decode the data before it. Paste lists each archive once and decodes all of
its selected members in one pass. A whole archive or a whole folder takes one pass however
many files it holds. If you select thousands of files but not their whole folder, or if the
folder holds a link or the archive has hidden members, 7zz gets each file by name, which
takes longer and can take a few passes.

If Yazi reads a member directly, Zippity starts a private reader for that archive. The
reader keeps its decoder open for sequential reads, uses bounded buffers, and restarts
decoding after a backward seek or a switch to another member. It exits with Yazi, when
its cache goes away, or after a while without reads. It isn't a system-wide service, and
it keeps no passwords on disk.

A streaming decoder may report an integrity failure only at the end of a read. Use the
paste keys when a failed extraction must leave the destination alone. They verify a
temporary copy before they replace anything.

## Editing archives

Open a single-volume ZIP, 7z, RAR, or tar archive and press Alt-e to start an edit
session. The tar may be plain or compressed with gzip, bzip2, xz, or zstd.
The header shows `[EDIT]`, then `[UNSAVED n]` once you stage changes. Stage them from the
archive actions menu (Alt-a):

| Change | How |
| --- | --- |
| Add | Yank local files or folders, return to the archive, and choose Add. Pasting into the archive during an edit session also stages them in the current folder. |
| Delete | Select members and choose Delete. |
| Rename | Hover a member, choose Rename, and enter its new path in the archive. With several members selected, their paths open in your editor, one on each line. Change the lines you want and keep their number and order. Members can trade names. |
| Replace | Yank one local file, hover a member, and choose Replace. |

![An edit session in website-backup.zip after renaming index.html to home.html, with the header counting one unsaved change](screenshots/edit-session.png)

Alt-v edits a member in your editor. It copies the hovered member to a private folder,
opens the copy in `$VISUAL` or `$EDITOR`, and stages what you saved as the member's
replacement. It starts an edit session if none is open.

Alt-s saves and Alt-d discards. Closing or locking an archive with unsaved changes asks
whether to save, discard, or cancel. Staged changes don't survive a crash, so keep the
files you added until the save finishes.

A save works on a private copy of the archive. Zippity checks the new archive and its
member list before it replaces the original. If the archive or a file you added changed
after you staged it, the save fails and leaves the newer data in place. Only one Zippity
save at a time can run on an archive. On macOS, a save keeps the archive file's own Finder
tags. You can extract a link you added only after the save.

Saving an encrypted archive needs one password that opens it, and the save keeps the
archive's encryption. Zippity reads archives whose members use different passwords, but
you may need another tool to edit them.

A save unpacks a compressed tar to a private tar, changes that, and compresses it again
at level 5. It leaves the tar's other members as they are stored. A member you rename
keeps its owner, permissions, and time to the second, and loses extended attributes.
tar.lzma, tar.Z, and tar.lz4 archives stay read-only, since no tool here writes them.

## Creating archives

Select local files or folders and press Alt-n. Choose a format, then answer what it
asks. ZIP, 7z, and RAR ask for the destination, compression, encryption, and volume
size. tar.gz, tar.xz, tar.zst, and tar.bz2 ask for the destination and a compression
level, and plain tar only for the destination. With one file selected, the dialog also
offers gz, xz, zst, and bz2, which hold that file alone.

- Compression levels are `0`, `1`, `3`, `5`, `7`, and `9`. RAR maps them to its six levels.
- After the level you can add `method=`, `dict=`, `word=`, and `solid=`, as in
  `9 method=PPMd dict=256m word=16 solid=off`. 7z takes LZMA2, LZMA, PPMd, BZip2,
  Deflate, Deflate64, or Copy, and ZIP takes the same except LZMA2. `dict=` sets the
  dictionary size, or PPMd's model memory. `word=` sets the fast bytes for LZMA and
  Deflate, or PPMd's model order. `solid=` takes on, off, or a block size for 7z. RAR
  takes only `dict=` and `solid=on` or `off`. The dialog offers each format's last
  settings again until Yazi restarts, or longer after `setup()`.
- ZIP encrypts with AES-256 or the older ZipCrypto. 7z and RAR use their own encryption
  and can also encrypt file names, which ZIP can't.
- A volume size of 0 creates one file. Split volumes must be at least 1 MiB.
- A tar that Zippity creates names no owner: 7zz stores neither your user name nor your
  user number in it.

Alt-z skips the dialog. It uses the format and compression you chose last, ZIP at level 5
until then, and no password. One item gets an archive beside it, and several items get
one in the current folder. The name follows the selection, as in `notes.txt.zip`,
`photos.zip`, or `archive.zip` for several items. If that name exists, Zippity adds
`_1`, `_2`, and so on. After a format that holds one file, such as gz, a folder or
several items get the tar of that compression, such as tar.gz.

Zippity copies the inputs to private staging, writes the archive there, and checks it
before publishing it. On macOS, exFAT and FAT volumes keep each file's attributes in a
`._name` file beside it. For a destination there, Zippity stages the inputs in the
temporary folder, so those files stay out of the archive. It refuses an existing destination and a destination inside a
selected folder. A split set appears as a new folder, such as `backup.7z.parts` holding
`backup.7z.001`, `backup.7z.002`, and so on, once the whole set passes its check. Zippity
never overwrites an existing volume set.

Inside selected folders, Zippity leaves out Finder's `.DS_Store` files, `Icon\r` folder
icon files, and `._*` AppleDouble files. A file with such a name that you select directly
still goes in.

Zippity stores symbolic links as links. It stores a link whose target leaves the
selection too, and the archive's listing hides it like any such link. An edit session
adds only links whose targets stay inside the archive.

## Save As

"Save as a new archive" in the archive actions menu (Alt-a) writes every member of the
open or hovered archive into a new archive through the creation dialog. It converts any
readable format, such as RAR, an ISO image, or StuffIt, into ZIP, 7z, RAR, or a tar
format, and it can add, change, or remove the password. Saving an encrypted archive
without a password asks you first. The source archive stays as it is.

The destination defaults to the source's folder and name with the new extension, plus
`-copy` when that path would be the source itself. Zippity copies the members out with
their modification times and permissions into private staging beside the destination,
checks them, and removes the staging afterwards. Finder metadata, such as `.DS_Store`
members and `__MACOSX` entries, comes along, and so do links. Save As refuses archives
with hidden members, nested archives, and archives with unsaved edits.

## Finder tags and icons

7-Zip doesn't read extended attributes, so Zippity carries Finder metadata itself. It
uses the AppleDouble layout that Finder and
[Archive Utility](https://en.wikipedia.org/wiki/Archive_Utility) use, with one
`__MACOSX/<folder>/._<name>` entry per item.

- On macOS, creating an archive, Alt-z, and additions in an edit session store Finder
  tags, label colors, and custom file icons. Other attributes, such as quarantine flags
  and download addresses, stay out.
- On macOS, extraction applies them to the extracted files and folders, including from
  archives that Finder made.
- On every platform, listings hide `__MACOSX` and the `._name` files beside their
  members. Extraction doesn't write them as files, and edits keep them with their members.
- Zippity doesn't keep custom folder icons. Finder stores them in an `Icon\r` file, which
  creation leaves out.

## Names in older encodings

Older Windows and DOS tools store member names in the encoding of the system that made
the archive, such as Shift-JIS or CP437, and the archive doesn't say which. 7-Zip reads
those names as UTF-8. Zippity then shows a stand-in character for each byte that isn't
UTF-8, and hides a name that holds a backslash byte.

Choose the encoding in the archive actions menu (Alt-a, then `n`): Shift-JIS, GBK, Big5,
EUC-KR, CP866, Windows-1251, Windows-1252, or CP437. Zippity then lists, previews,
extracts, and edits the members under the names that encoding reads. A save leaves the
stored names it doesn't touch as they are and writes new names as UTF-8.

The choice lasts until Yazi quits. `names` in `setup()` sets the encoding for every
archive. Names that are valid UTF-8 stay as they are under any choice.

## Passwords and private data

Passwords stay in memory and reach the helper through stdin or a private local socket.
They never go into command-line arguments, environment variables, configuration, or
input history. You type a new archive password twice.

Lock (Alt-l) and quit remove Zippity's caches. If cleanup fails, Zippity tells you and
still lets you quit. Yazi's previewers and external viewers may keep caches of their own.
Listings that need a password never go into the member cache.

A crash or a forced exit can leave private cache folders or `.zippity-*` partial files
behind. Each cache folder contains a `.zippity-cache` marker. Remove one with:

```sh
zippity --clean-cache /path/to/zippity-cache-directory
```

The command removes only marked, private folders directly inside the temporary folder.
Removing files doesn't securely erase them from disk.

## Limits

- Listings hide hard links, links whose targets leave the archive, special files,
  alternate streams, and names with unsafe paths or control characters. Zippity reports
  how many it hid, never extracts them, and doesn't edit archives that have any.
- 7zz prints a newline in a member name as `_`, so such a member shows that way, and
  Zippity can't extract it.
- Zippity doesn't support archives with duplicate paths.
- An index holds at most 200,000 entries, 16 MiB of paths, and 64 MiB of listing output.
- An edit session holds at most 10,000 changes. A large save needs disk space for a copy
  of the archive and the staged inputs.
- Zippity refuses RAR edits that involve names that look like wildcards, so that `rar`
  can't change other members.
- A listing gets 60 seconds, or the `listing_timeout` you set. An extraction gets one
  hour plus one second for each MiB it writes. Compressed-tar traversal and writes get
  one hour.
- On exFAT and FAT volumes, macOS can't rename a file without replacing one. Zippity
  takes the free name with an empty file, then moves the finished copy over it. A
  program that writes the same name between those two steps loses its file.
- You can't edit existing split sets or nested archives in place. Extract them to a
  standalone archive first.
- Some actions take several passes over the archive, so edits that mix renames, additions, and
  deletions, and random seeks in solid archives, can be slow.

## Development

Run `bash scripts/check.sh` with Rust, 7zz, Yazi 26.9.1 or nightly,
[`file`](https://www.darwinsys.com/file/), [Lua](https://www.lua.org/),
[Python 3](https://www.python.org/), [tmux](https://github.com/tmux/tmux), and
[zstd](https://github.com/facebook/zstd) on PATH. Package and image fixtures use their own
tools when present: [dpkg-deb](https://manpages.debian.org/trixie/dpkg/dpkg-deb.1.en.html),
[arj](https://arj.sourceforge.net/), [gcab](https://gitlab.gnome.org/GNOME/gcab),
[cpio](https://www.gnu.org/software/cpio/), [makensis](https://nsis.sourceforge.io/),
[rpmbuild](https://rpm.org/), [wimlib-imagex](https://wimlib.net/),
[mksquashfs](https://github.com/plougher/squashfs-tools),
[mkfs.cramfs](https://github.com/util-linux/util-linux),
[mke2fs](https://e2fsprogs.sourceforge.net/),
[mkfs.vfat](https://github.com/dosfstools/dosfstools) with
[mtools](https://www.gnu.org/software/mtools/), mkntfs with ntfscp from
[ntfs-3g](https://github.com/tuxera/ntfs-3g), [sfdisk](https://github.com/util-linux/util-linux),
[qemu-img](https://www.qemu.org/docs/master/tools/qemu-img.html),
[img2simg](https://android.googlesource.com/platform/system/core/+/refs/heads/main/libsparse/),
lz4, [compress](https://github.com/vapier/ncompress),
[zip](https://infozip.sourceforge.net/Zip.html), and unar, plus
[hdiutil](https://ss64.com/mac/hdiutil.html),
[xar](https://github.com/apple-oss-distributions/xar), and
[pkgbuild](https://keith.github.io/xcode-man-pages/pkgbuild.1.html) on macOS. The suite
tests the RAR writer when a licensed or evaluation `rar` is on PATH. The Yazi steps run the
`yazi` on PATH, so run the suite once with each Yazi version you support.

Install them on Debian 13:

```sh
sudo apt install file lua5.4 python3 tmux zstd arj gcab cpio nsis rpm wimtools squashfs-tools \
  util-linux-extra e2fsprogs dosfstools mtools ntfs-3g fdisk qemu-utils \
  android-sdk-libsparse-utils lz4 ncompress zip unar
```

On Arch Linux:

```sh
sudo pacman -S --needed file lua python tmux zstd dpkg arj gcab cpio rpm-tools wimlib \
  squashfs-tools util-linux e2fsprogs dosfstools mtools ntfsprogs qemu-img android-tools \
  lz4 ncompress zip unarchiver
yay -S nsis
```

macOS has `file`, hdiutil, xar, and pkgbuild, and the Xcode Command Line Tools add
Python 3. Add the rest with Homebrew:

```sh
brew install lua tmux zstd lz4 unar
```

The suite covers the Rust backend, filesystem safety, formats, encryption, split sets,
staged saves, cancellation, the native reader, and the Yazi workflow itself.

It ends with `tests/bench.py` on a release build. The benchmark compares the helper with
7zz doing the same work, on archives of up to 199,000 files. It times listing, previews,
extraction, integrity checks, and nested archives, plus opening an archive and Alt-x in
Yazi. With `ZIPPITY_BENCH_BUDGET=1` it fails when the helper goes over its budget.
Timings vary with machine load, so that check is opt-in.

## License

MIT. See [LICENSE](LICENSE). The RAR test fixtures keep
[libarchive's license](tests/fixtures/COPYING). External archive tools have their own
licenses.
