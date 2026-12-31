<!-- markdownlint-disable MD013 -->

# 40217S Scourge Uploader

Puts the latest robot program on the V5 brain from a Windows laptop, a Mac or an Android phone, over a USB cable. It is made for the members of VEX team 40217S "Scourge" (Chapin High School, El Paso, TX), and it needs the team password.

- [Install on Windows](#install-on-windows-one-time), [on a Mac](#on-a-mac) or [on an Android phone](#on-an-android-phone-no-laptop-needed)
- [Upload](#upload-every-time)
- [Controls](#controls) and [match setup](#before-every-match-set-up-the-robot-on-the-controller)
- [Measure the robot](#measure-the-robot)
- [If something goes wrong](#if-something-goes-wrong)

---

## Install on Windows (one time)

1. Open the Start menu, type `PowerShell`, and open **Windows PowerShell**.
2. Paste this line and press Enter:

   ```powershell
   irm https://scourge-results.scourge.workers.dev/install.ps1 | iex
   ```

3. The installer asks for the **team password**. Type it (nothing shows as you type) and press Enter. Ask the programmer if you do not have it.

The installer checks the password and downloads the official PROS uploader and the Scourge Uploader app. You stay signed in on your Windows account for 30 days, or until the password changes. It saves the sign-in, never the password itself. It then adds a **Scourge Uploader** shortcut to your Desktop and Start menu and opens the app.

## Update the uploader

The uploader can update itself. If your copy is an old one that cannot, run the install line above one more time. That is the last time you have to do it by hand.

Clicking **Get latest code** also updates the uploader whenever a newer one is published. It downloads the new version, checks its fingerprint, restarts, and then gets the code. If the update check fails, the code download still works.

If the team password changes, the app asks for the new one. To sign in again on purpose, click **Change team password** in the main window.

## On a Mac

There is a Mac version with the same features (uploading, Robot tests, and self-update). It needs an Apple silicon Mac on macOS 26 or later, and the PROS extension installed in VS Code.

1. Ask the programmer for `ScourgeUploader-mac.zip` and double-click it.
2. Drag **Scourge Uploader** into your Applications folder and open it.
3. The first time, macOS may say it can't check the app. Open **System Settings > Privacy & Security**, scroll down, and click **Open Anyway**.
4. The app asks for the **team password** when it opens. Type it once and the app keeps you signed in (it saves a 30-day sign-in, never the password). If the password changes, the app asks again. To forget it, choose **Robot > Sign Out**.

After that, clicking **Get Latest** also updates the Mac app when a newer one is published. On a Mac, buttons use title case (**Get Latest**, **Upload to Robot**, **Put Tester on Robot**), and **Robot Tests** is a section you open below the status line.

## On an Android phone (no laptop needed)

There is also a web version for when the laptop has no internet. It runs in Chrome on an Android phone and talks to the brain over USB. It also works in Chrome or Edge on a computer. iPhones and iPads can't do it, because their browsers can't use USB devices.

You need a USB-C OTG adapter (or a USB-C to micro-USB data cable) between the phone and the brain.

1. While you have internet, open [scourge-results.scourge.workers.dev](https://scourge-results.scourge.workers.dev/) in Chrome. It asks for the **team password**. Once you are in, it downloads the latest code and checks every file's SHA-256 hash.
2. Open Chrome's menu and tap **Add to Home screen** (or **Install app**). The uploader then opens like an app and works offline.
3. At the robot, plug the phone into the brain (not the controller) and turn the brain on.
4. Open the uploader, check the build in the drop-down, and tap the big button, which names the robot (**Upload to METEOR**). It puts every program the build has on its slot (see [Modes](#modes)). The first time, Chrome and Android ask you to allow the brain. Keep the cable in until it says it's done.

The web version uploads the same files the same way PROS does, including the same compressed library, so switching between the phone and a laptop doesn't make the brain erase the other modes. It has the same build drop-down as the laptop apps (see [Pick a build](#pick-a-build)), with builds kept in the browser's storage on that phone, and the same **Robot Tests** section: **Record Results** reads the robot over the same USB cable, and **Send Results** sends them like the laptop. The web version has sent recordings from the real robot, but we haven't confirmed one from a phone yet.

The web version stays signed in for 30 days. **Sign Out** at the bottom of the page makes the phone forget everything it stored (the password session, downloaded builds, route files and the saved map), so downloaded builds are gone until you sign in and download again.

The web version also has a **Route Map** tab beside **Upload**. It shows the robot's field map, its taught and recorded runs, and where a run missed. Pick results `.csv` files and `map-data.json` files with **Add Files**. The laptop app records results to the `Scourge Robot Data` folder in Documents, and you can move them to the phone with AirDrop, a cloud drive, or a cable. The files are kept on that device only (in the browser's own storage, up to 20 MB) and are never uploaded. The tab works offline once the uploader has been opened online. Unlike uploading, it works on iPhones and iPads too.

The third tab, **Practice**, opens the team's driving simulator in the page. It has a **Full Screen** button and short steps for a VEX V5, PlayStation or Xbox controller. Only someone signed in with the team password can open it, never an alliance partner. Its page is not part of this repository (see [relay/README.md](relay/README.md)). After you have opened it once, it works offline too. It closes when you leave the tab and stays closed while an upload or a recording runs.

### Share the match auton with an alliance partner

Once you are signed in, the Route Map tab has a **Share with an Alliance Partner** panel. Add a team by name and give it its own password, at least 8 characters. Each partner team gets a different one. Pick which build they see: the one on the map, or **Always the newest build**. Then tick which route maps that team may see (new teams start with the match auton from both starts), and tap **Copy Message** and send it to them. It reads like this:

```text
40217S Scourge match auton
https://scourge-results.scourge.workers.dev/partner.html
Password: tidewater
```

The partner opens the link on a phone or laptop and types the password. They see only the predicted paths of the routes you ticked for their team, in the same field map, with play and scrub. If you ticked more than one, a drop-down lets them switch. They can't see recorded runs, plans, other routes, other builds, or the team password, and the page has no uploader. The server sends only the ticked routes, so none of the rest ever reaches their phone.

A password like a team name is easy to guess, and the panel says so, but it is allowed if it has 8 characters. **Remove** takes a team's access away within a minute. Passwords are not case sensitive. Any change, including a removal, can take up to a minute to reach every Cloudflare location.

## Upload (every time)

1. Plug a USB data cable into the **brain** (not the controller) and turn the brain on.
2. Open **Scourge Uploader**.
3. If it says newer code is available, click **Get latest code**. On the very first launch it downloads the code for you.
4. Check the robot (see [Pick a robot](#pick-a-robot)) and the build in the drop-down (see [Pick a build](#pick-a-build)).
5. Click the big button, which names the robot (**Upload to METEOR**), and keep the cable plugged in until it finishes. The app first checks that the brain is on that robot (see [Pick a robot](#pick-a-robot)). It uploads every program the build has, one after another: for Meteor four, to slots 1 to 4 (see [Modes](#modes)). If one fails, it stops and says which slots finished. Click it again to finish.

When it is done, the programs show on the brain. Run one from the brain screen. The message names the build that went on, for example "Uploaded Build 308 to slots 1, 2, 3, and 4."

### Pick a robot

There is code for three robots: **Meteor** (the first robot, picked until you change it), **Chronos**, and **Supernova**. All three uploaders have the same three buttons at the top of the build section, and remember which one you picked. Everything below them follows: the builds, the newest one, kept builds, **Get latest code**, and the slot list. Each robot also remembers its own picked build. Picking a robot downloads nothing until you click **Get latest code**.

**A build made for another robot never uploads.** The app reads which robot a build is for from the build itself. If that is not the robot you picked, the upload button is off and the status line says which one to pick. A build that does not say is not uploaded either.

**The app also looks at the brain.** Another robot's code drives the wrong motors, so before it sends anything the app reads the program names on the brain. Names like "Scourge Auton Test" are Meteor's. Chronos and Supernova have their own name in theirs. If the brain still has programs of Fireball on it, a robot the team no longer has, the app says so and uploads nothing to it. If the brain is going on another robot, tap **Settings** on its screen, then **Delete programs**. That removes every program on it. If the brain is another robot's, the app says so in big letters and sends nothing unless you click past it. A new or cleared brain names no robot, so the app asks once whether it is the robot you picked. If the brain can't be read within half a minute, it asks too. **Cancel** is always the default.

Meteor has slots 1 to 4 and the **Robot tests** section. Chronos and Supernova have slots 1 and 2. The Route Map shows Meteor's routes whichever robot is picked. A robot with nothing published yet says so, and has nothing to upload.

Each robot has its own look: a picture on its button and its own colors through the whole app, so it is plain to see which robot you are about to upload to. To go back to the plain look, open **More** in the web app, **Details** on the Mac or **Show details** on Windows and switch **Robot Themes** off. Everything works the same either way, and each device remembers the switch. The pictures are in `web/look`; after changing one, run `node scripts/embed-look.mjs`, which copies them into the Windows app, and raise `$script:UploaderVersion` in `ScourgeUploader.ps1` first: without a new version no computer updates.

### Pick a build

Every push to the robot code publishes a build, so one work session can make several in a row. The last build of a session is a **full build**. The Windows, Mac and web apps keep these builds of the picked robot on the device:

- **Newest**: the newest published build (for Chronos and Supernova, the newest full build when there is one). If it is not a full build, the drop-down calls it a test build.
- **Full builds**: the last three full builds, each with a note on what it changed. They are listed in [`full-builds.json`](full-builds.json). A full build that cannot be downloaded still counts as one of the three.
- **Kept**: any build you chose to keep (see below).

**Get latest code** downloads any of these it does not have yet and removes that robot's other builds (none for a robot with no full builds listed), so after one online click you can upload any of them with no internet. The build you are using is never removed. The **Robot code** section shows a drop-down in place of the build title, grouped as above, with each build's number, build time, and note, for example "Build 313   Nov 7, 10:36 AM   RECF: right Goal + roller". Pick one and the title, the upload button, **Put tester on robot** and the Route Map prediction all switch to that build. The app remembers your pick. If you pick an older build on purpose, **Get latest code** leaves it picked; if you were on the newest, it moves up to the new newest. Going back to an older build puts older code on the brain, so check the build number in the drop-down before you upload.

**Keep a build.** Pick it, click **Keep this build...** under its details, and give it a name of up to 40 characters, for example "Practice auton". The name shows in the drop-down, the status line, and the upload message, always with the number: "Practice auton (Build 308)". **Rename...** changes the name, and **Stop keeping** lets **Get latest code** remove the build again. Kept builds belong to that laptop or phone.

**Older build...** at the bottom of the drop-down lists every published build of the picked robot. Pick one and the app downloads it, checks it against that build's own SHA-256 hashes, and uses it. It stays until the next **Get latest code** unless you keep it. The list comes from the team's server, so it needs internet.

## Modes

Meteor's code is built four ways, and the upload button puts all four on the brain, each in its own slot. (Chronos has two programs, listed by name. Supernova has its event program in slot 1, which is the one for every event, and its practice program in slot 2, for home.)

| Mode | Slot | What it does |
| --- | --- | --- |
| Competition | 1 | The full match program. This is the one to use at events |
| Auton Test | 2 | Pick the color, side, and routine on the controller (see [Before every match](#before-every-match-set-up-the-robot-on-the-controller)), then press **A** to run the auton and **B** to stop it. No driving |
| Drive Test | 3 | Driving only. Autonomous does nothing |
| Cascade Only | 4 | Only the lift (cascade), for troubleshooting it. The brain screen shows each lift motor's position, speed, current and temperature. Builds before the rename have Auto Pathing here instead; teaching routes is now in Auton Test |

If a slot says **Not in this build**, that build is older than the mode, and the upload skips that slot (it keeps its old program). Click **Get latest code**, pick a newer build in the drop-down, or ask the programmer.

## Check the drive (first time, and after any rewiring)

Do this before driving, so a wrongly wired motor shows up on a screen instead of on the field.

1. Put the robot flat on the floor, not on a stand, with about 2 feet of open space on every side.
2. Turn on the controller and run the program from the brain. Do not touch the robot for 3 seconds while its sensors calibrate.
3. Pick Color and Side on the controller (see [Before every match](#before-every-match-set-up-the-robot-on-the-controller)), set Auto to **Check: drive + sensors**, and press **A**.
4. **Hold D-pad Down** on the controller for 1 second to start. The robot turns a little one way, then the other, rolls forward a few inches, and backs up. Press **D-pad Down** again (or hold it) at any time to stop it.
5. Take a photo of the brain screen and the controller screen and send it to the programmer.

Each line reads OK, REVERSED, NO TURN, or NOT TURNING. Only drive with the sticks once both **Left** and **Right** say OK.

Holding **D-pad Down** only starts a test when the robot is not plugged into a field or competition switch.

## Controls

| Control | What it does |
| --- | --- |
| Left stick | Drives forward and back. Pushing it forward drives the robot backwards, on purpose |
| Right stick | Turns. With it centered the robot holds straight on its own |
| R1 | Nothing while driving (the intake was taken off). L1 + R1 held together opens the match setup, see below |
| L1 (hold) | Roller |
| L2 (hold) | Lift down, only while held. It slows down and stops at the bottom, so holding it longer does nothing. Turn the robot on with the lift all the way down |
| B (hold) | Lift up, only while held, all the way to the top |
| Y | Up to the next alliance goal height. The first press from the bottom goes to a goal with one Pin on it, since one Pin by itself on an empty goal can't score. Each press after that goes one Pin higher, up to a goal with 5 |
| D-pad Right | Up to the next neutral goal height. Neutral goals start with a Pin in them, so the first press from the bottom clears that Pin, and each press after that goes one Pin higher, up to 4 of ours on top of it |
| A | Down to the next goal height, and from the lowest one to the bottom |
| R2 | Reset: open the claw and lower the lift to the bottom. The claw can't close until the lift gets there. Hold it for one second and the lift goes limp; let go once it has settled to the very bottom, and that becomes the new bottom |
| D-pad Left | Nothing while driving (reset moved to R2) |
| D-pad Up | Nothing while driving (the claw no longer tilts down) |
| D-pad Down | In a match: lift up to the "one Cup and one Pin" height. Off the field: a short press does the same, and holding it for 1 second starts the selected auton as a test (press it again to stop) |
| X | Open or close the claw (switches each press) |

The claw stays tilted up and starts open. With the lift at the bottom, it closes on its own when a Pin or Cup comes within about 7.5 cm (75 mm), then lifts it about half an inch off the floor, and opens on its own if the Pin or Cup it was holding is gone. Press **X** to open or close it yourself. For the auton preload, push the Pin into the open claw by hand before the match: it closes on the Pin by itself.

The robot also handles Toggles for you. When one of its side toggle sensors is right next to a wall Toggle and a color is picked, the roller turns the Toggle until it sees our color, then stops. Holding **L1** still spins the roller by hand and overrides it. Line 1 of the brain screen shows a short toggle status. It can read `OURS`, `SPIN`, `THEIRS`, `OTHER`, `UNSURE`, `NO TGL`, `NO COLOR`, `SENS ERR`, `STALL`, `RETRIES`, or `MISSED` (it spun for three seconds without finding our color, so it gave up until the robot leaves that Toggle).

Start the program with the lift all the way down.

## Before every match: set up the robot on the controller

When the program starts, the controller shows three rows (**Color**, **Side**, and **Auto**), and **the robot does not drive until you finish this setup**.

1. **Up / Down** picks a row. The `>` marks the row you are on.
2. **Left / Right** changes the row. Color is RED or BLUE and Side is LEFT or RIGHT. On the Auto row, Left and Right step through the routines.
3. **A** confirms. It only works once Color and Side are both picked. The controller then shows your choice, such as "RED LEFT Match".

Left and right are as seen by the drive team, standing at your own alliance station and looking at the field.

To change it later, hold **L1 + R1** for one second. The setup opens again and the robot stops until you press **A**. The roller runs for that second.

The brain buttons still work as a backup. The left button picks RED, then LEFT, and the right button picks BLUE, then RIGHT. After that, the two buttons step through the routines, and the middle one starts over. Picking the side on the brain also finishes the setup.

- **Color** sets which color the Toggle roller spins to. With no color picked, the toggles never spin on their own.
- **Side** picks which version of the match route runs. A match route will not run if no side is picked, and the brain says "NO SIDE PICKED".
- **Routines** are "Match: AWP (mirror)" (the default, since Build 48), "Do nothing", "Match: solo AWP", "Skills (60 s)", and the check, tune, and demo routines. Check the summary line after A: it shows the routine that will run. Use "Match: solo AWP" only when our partner has no auton. It needs the RIGHT side.

## Measure the robot

With Meteor picked, the uploader has a **Robot tests** section. It puts a separate program on the brain that measures the robot, so the programmer can set real numbers instead of guesses.

1. Click **Put tester on robot**. This puts a program called "Scourge Tester" on slot 8. It does not replace the match program.
2. Plug the USB cable into the brain (or the controller) and click **Record results**. The button becomes **Stop recording**, and the app shows how many values it recorded. You can't upload while it is recording.
3. Turn on the controller and run "Scourge Tester" from the brain. It opens on **Start full test**. Put the lift all the way down, empty the claw, and give the robot room (8 ft in front, 3 ft all around). Then press **A** (or the brain's middle button) once. The 10 tests run one after another. The run pauses whenever a step needs your hands (a Pin or Cup in the claw, a Toggle face to show, a measurement to type, or aiming the robot before it drives). Press **A** to go on. **B stops the whole run at once.**
4. When a test needs a number, D-pad Up and Down change it by 0.25, D-pad Left and Right change it by 1.0, and **A** saves it.
5. When it finishes, click **Stop recording**, then **Send results**. The results go straight to the programmer as an issue in the team's private data repository. You don't need a GitHub account, and the status line shows the issue number. If that can't reach the server, your browser opens a new issue with the results filled in instead (or copied, if they are too long: paste them with Ctrl+V). Then you need to be signed in to GitHub with an account the programmer added to that repository.

These are the tests:

- **Lift directions:** the lift must start fully down. A short, gentle push up that checks all three lift motors turn the same way, and that the spool sensor (port 9) goes up with them. If it says a port is the wrong way, stop and tell the programmer: that motor is fighting the other two. If it says the spool reads backward or is missing, the lift still works but falls back to the motor encoders. The full test stops here if it fails.
- **Lift travel and speed:** the lift must start fully down.
- **Lift height map:** you measure the bottom of the claw with a tape and enter the inches.
- **Lift presets:** drive the lift to each goal height with D-pad Up and Down and press **A**. **X** skips one.
- **Drive straight:** needs 8 ft clear in front.
- **Drive turn:** needs 3 ft clear all around.
- **Toggle colors:** put each sensor next to each Toggle face.
- **Roller per face.**
- **Claw distance:** empty, Pin, Cup, wall, and a dropped Pin.
- **IMU drift:** keep the robot still for 30 seconds.

To run one test by itself, use the brain's left and right buttons (or D-pad Left and Right) to pick it, then press **A**.

The results are also saved on the laptop in `Documents\Scourge Robot Data`. The **Open folder** link opens it.

## Practice (Windows and Mac)

The **Practice** tab runs the team's driving simulator inside the app's own window, with the app's own sign-in. F11 on Windows, or the button in the header, makes it full screen. The page is private and not part of this repository: the app gets it from the relay, keeps a copy on this computer so it opens without internet, and says when a newer one is there. The copy goes when the sign-in ends. The page can reach no address.

The simulator and the robot never run at once: it closes while an upload or a recording runs and comes back after. **Save this run** in the simulator asks where the file goes: to the team, where it is filed as simulated and never as a robot run, or into a file.

On Windows the page runs in WebView2, which current Windows brings along. The first opening gets three small files of Microsoft's from nuget.org (about 10 MB to download), checked by fingerprint. If WebView2 is missing or fails, the simulator opens in the browser instead, and **Show details** says why.

## Route Map (Windows and Mac)

The **Route Map** tab at the top right of the window shows the path recordings that the robot sends over USB. The **Upload** tab is the same as always.

- The field is drawn to scale with the tile seams, the Goals, the Toggles, and the Autonomous Line. Alliance Goals are filled circles, neutral Goals are open circles, and the opponent's are squares.
- The route list comes from the prediction for the picked build: AWP, then built-in match routines such as BACKUP (Left and Right, like AWP; one predicted from a single start, such as Solo AWP, opens on that side), then every Skills routine (Skills, OSkills, Skills 5+5, and any later one) in the prediction's order, then RECF, then the taught routes. A Skills routine is drawn on the Skills field from its one fixed start, never mirrored.
- Picking the **RECF** route (under AWP and Skills) switches to the Pinnacle field: the same Goal symbols, plus the tape lines, roller bars, loaders, Cups, Pins, and wall objects. It is drawn as the field really is, never mirrored, and its positions are read off the manual's figures, so they are good to about 1 in. A plan whose first line is drawn on the Pinnacle field is sent as a Pinnacle plan.
- The list on the right has every recording in `Documents\Scourge Robot Data` (all the `results-*.csv` files), newest first. Click one to draw it. Runs are listed under the route they belong to when AWP, a Skills routine, a built-in routine or RECF is picked: a taught route first, then the route whose label in the prediction is the run's label, then a run labeled OSkills or Skills 5+5 goes to that routine when the prediction has it, then any run longer than 20 s (a match auton stops at 15 s) is Skills, then the label the robot recorded, otherwise AWP. Picking a taught route lists every recording. The view frames the path. **Whole field** shows the entire field instead.
- Marks on a path have their own shapes: Drop, Pin, Stack, Toggle, and Push. The small box is the robot at its last position. A recording made on the right side is shown mirrored onto the left side, and its list row ends in (R).
- **Last run** lists how far each step ended from where it aimed. Green is under 1 in, amber is under 3 in, and red is 3 in or more.
- A recording with missing rows is left out, and the tab says which rows are missing. If the same recording was sent twice, it shows once.
- **Draw a plan** sketches a proposed autonomous route on the whole field, over the predicted route. Drag to draw a line (each runs from its dot to its arrow). Click a line to add what the robot does there, like Score on Goal or Grab stack, and give it a detail if you like. Name the plan, then click **Send plan**. It goes to the programmer as an issue, using the team password you already signed in with. A plan is only a proposal: it never changes a route or the robot code. The drawing is kept until you close the app, and a plan that fails to send stays on the field.

The tab reads the files when you open it, when you click **Refresh**, and when **Stop recording** finishes.

---

## If something goes wrong

- **"No brain found":** use a cable that carries data (some only charge) and plug it into the brain, not the controller. Make sure the brain is on and VEXcode is closed.
- **"More than one VEX device plugged in":** unplug everything except the brain.
- **"No internet connection":** connect to Wi-Fi and click **Get latest code**. You can still upload the code you already have.
- **SmartScreen or antivirus warning:** the PROS uploader has no code signature, so Windows may warn about it. The installer downloads the official release from [purduesigbots/pros-cli](https://github.com/purduesigbots/pros-cli).
- **Scripts blocked:** some school-managed laptops do not allow running scripts. Use a personal laptop or ask the programmer.
- **Uninstall:** remove the `%LOCALAPPDATA%\ScourgeUploader` folder along with the Desktop and Start menu shortcuts named Scourge Uploader. Unless you use PROS for other projects, delete the PROS settings folder at `%APPDATA%\PROS` as well.

---

## How it works

The robot source code is private. Each time the programmer pushes to the main branch of the private repository, GitHub Actions builds it and publishes the compiled program to this repository's [Releases](https://github.com/Whyater/40217S-Uploader/releases). A release has the robot program (`hot.package.bin`, `cold.package.bin`, `project.pros`, plus `auton-test-hot.package.bin`, `drive-test-hot.package.bin`, and `cascade-hot.package.bin` for the other modes in newer builds; builds before the slot 4 rename have `autopath-hot.package.bin` instead), the Scourge Tester (`tester-hot.package.bin`, `tester-cold.package.bin`, `tester-project.pros`, in newer builds), and `release.json` (the build's tag, title, notes, and time, plus SHA-256 hashes of the other files).

**Get latest code** first checks for a newer uploader (see [Update the uploader](#update-the-uploader)). Then it downloads the newest release, plus the last three full builds, and, when a release lists SHA-256 hashes, checks each file before using it. The full builds come from `full-builds.json` on this repository's main branch. If it cannot be read, the app uses the copy it saved last time; if there is none, it fetches only the newest build and removes nothing. To mark a full build, add its tag and a short note to `full-builds.json` on main; the order of the entries does not matter. Nothing is built on your laptop. **Upload to robot** hands those files to the official PROS command line tool, pros-cli 3.5.6.

The web version is in `web/`. The relay Worker (`relay/`) serves it behind the team password, and `.github/workflows/deploy-relay.yml` deploys it, so the web app and the server it talks to share one address. The old GitHub Pages address only says that the page has moved. Every call goes to that same server (`/builds`, `/asset`, `/map`, `/plans`, `/results`, `/partners`), signed in by a session cookie, and **Older Build...** lists builds from `/builds` and downloads them through `/asset`. A separate workflow (`.github/workflows/publish-web.yml`) only runs the web tests. Every build is checked against its own `release.json`. The web app sends them to the brain with its own port of the pros-cli 3.5.6 upload code. Its tests replay real pros-cli uploads and check every byte matches. The Route Map tab is the same page the laptop apps use (`web/map.html`), shown in a frame, with the file handling in `web/mapdata.js`, `web/mapstore.js`, and `web/maptab.js`. The partner page is `web/partner.html` and `web/partner.js`. It loads the same map in a partner mode that shows only the routes ticked for that partner and has no drawing tools, and it never loads the uploader's code. The share panel is `web/mapshare.js`, and both use `web/partnerdata.js`.

The installer downloads pros-cli from [github.com/purduesigbots/pros-cli](https://github.com/purduesigbots/pros-cli) and checks its SHA-256 hash before using it. The app and its files go into `%LOCALAPPDATA%\ScourgeUploader` (the builds sit in its `builds` folder, one folder per build; `robot.json` remembers the picked robot, `selected.json` Meteor's picked build, `selected-chronos.json` and `selected-supernova.json` the others', `kept.json` the kept builds and their names, and `full-builds.json` the last full-builds list it read). pros-cli also writes a small settings folder at `%APPDATA%\PROS`. Apart from those two folders and the two shortcuts, nothing else on your system changes.

## Status

- Programs from the releases have been running on the real robot since October 2026. A brand new build usually hasn't yet. The note on a full build usually says whether it had run on a robot when the note was written. Ask the programmer if you aren't sure.
- The Mac and web versions have both sent recordings of real robot runs, including one on a competition field in December 2026.
- CI installs and tests the Windows app on every change, up to the USB step. It can't test an upload to a real brain.
- An upload from an Android phone has only been confirmed against a simulated brain.
- Sharing with an alliance partner is live and covered by the relay's tests. It has not been used at an event yet.
- The **Practice** tab has not been confirmed on a team member's Windows PC or with a real controller yet.

## Limitations

- The Windows app is Windows only. The Mac app needs an Apple silicon Mac, and the web version needs Chrome on Android or Chrome or Edge on a computer.
- Each upload needs a data USB cable straight to the brain.

## License

All rights reserved. See [LICENSE](LICENSE). Third-party components bundled in the compiled program are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
