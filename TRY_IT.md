# Try Nexus on your own devices

This folder holds a phone build that is ready to install. The desktop build has
to be made on the PC itself, because this workspace has no desktop tools. Both
steps are below.

## 1. Put Nexus on your phone

The file is one folder above this project:

`../downloads/nexus-1.0.1-android-arm64.apk` — about 207 MB.

1. Copy that file to your phone (cable, cloud drive, or a message to yourself).
2. Tap the file. Android says the app cannot be installed from this source.
3. Tap **Settings** in that message, turn on **Allow from this source**, then
   go back.
4. Tap the file again and choose **Install**, then **Open**.

This build is for 64-bit ARM phones. That is every normal phone from the last
several years. It installs over an older Nexus only if the old one was built
from this same project; if Android refuses, remove the old Nexus first.

## 2. Put Nexus on your PC

The PC needs Flutter installed. The project is in this folder, on the branch
`plan/reshape`.

### Linux

Install the desktop tools once:

    sudo apt install clang cmake ninja-build libgtk-3-dev pkg-config

Then, in this folder:

    flutter build linux --release

Run it with:

    build/linux/x64/release/bundle/nexus

### Windows

1. Install Visual Studio, and tick **Desktop development with C++**.
2. In this folder, run:

       flutter build windows --release

3. Run `build\windows\x64\runner\Release\nexus.exe`.

On Windows the "Focus a window" control does not work. It is Linux only, and
the app says so on the row. Opening a file and running a saved command work on
both.

## 3. The short path to see it work

Your phone and your PC must be on the same Wi-Fi, and Nexus must be open on
both.

On the PC:

1. **Settings → This PC**.
2. **Add a folder**: pick a folder you want your phone to reach.
3. **Add a command**: give it a name (say "Say hello"), and the text
   `echo hello`. Leave the working folder empty.
4. Leave Nexus open.

On the phone:

1. **Settings → Devices → Pair**, and scan the code the PC shows. (If a phone
   is already paired, skip this.)
2. **Actions**, then the section **On your PC**.
3. Tap **Choose a saved command…**, pick "Say hello".
4. The PC asks you a question: **Run "Say hello" on the PC?** Say **Run it**.
5. The phone shows the PC's own answer: `Ran "Say hello" on the PC.`

The next time you pick that command it runs without asking. That yes is
remembered for that one command only.

To try opening a file: on the phone tap **Choose a file or folder…**, walk into
the folder you shared, and tap a file. It opens on the PC. A folder you did not
share never appears in the list.

## 4. If something is wrong

- The phone says "no PC is paired yet" or that the PC is not reachable: check
  that both are on the same Wi-Fi, that Nexus is open on the PC, and that the
  pair is listed under **Settings → Devices** on both.
- The PC answers with a sentence, not a success: read the sentence. It says why.
  "No folder is shared from this PC yet" means step 3.2 was not done or the
  folder was removed.
- Nothing happens at all and the phone waits, then says the PC did not answer:
  the two cannot see each other. Try pairing again.

The log is on the PC: **Settings**, tap the version row at the bottom seven
times, and the **Developer Logs** tab appears. The lines that say why a request
was dropped are there.

## 5. Where this stands

- Known to work: the phone build is signed and passes the install check; the
  PC page, the two lists, the phone pickers and the request path pass 2,312
  automatic tests.
- Untested: nothing has run on a real phone or a real PC yet. The folder
  picker, opening a file and focusing a window were only ever replaced by
  stand-ins in tests.
- Most likely to break first: the folder picker on the PC, because it is the
  one part that depends on the desktop's own file dialog.
