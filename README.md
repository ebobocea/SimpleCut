# SimpleCut

A simple video editor for the Mac, written in Swift with Apple's own frameworks and nothing else. It runs natively on Apple silicon, and still runs well on older Intel laptops.

![SimpleCut with the showcase project open](screenshot.jpg)

## Why it exists

SimpleCut was made for one situation: an older MacBook Pro that Apple no longer supports, upgraded to macOS Sequoia with [OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher). The upgrade worked, but iMovie kept crashing. The laptop was still good enough to edit video, so it needed an editor that could cope with its graphics drivers.

The Mac it was designed for:

| | |
|---|---|
| **Model** | MacBook Pro (Retina, 15-inch, Mid 2015) |
| **Processor** | 2.2 GHz quad-core Intel Core i7 |
| **Graphics** | Intel Iris Pro, 1536 MB |
| **Memory** | 16 GB |
| **System** | macOS Sequoia 15, installed with OpenCore Legacy Patcher |

### What went wrong in iMovie

To run Sequoia on this Mac, OpenCore Legacy Patcher puts back older graphics software that Apple has removed. A crash report from iMovie 10.4.4 on macOS 15.7.1 shows iMovie failing about ten seconds after it was opened, while drawing thumbnails:

- iMovie was preparing one of its own Metal shaders (`HGMetalFunctionCache::_createFunctionWithSource`).
- It called something that wasn't there (`doesNotRecognizeSelector`), and the app crashed.
- The older graphics software was loaded at the time (`MetalOld.dylib` and `AppleIntelHD5000GraphicsMTLDriver`).

The likely cause is that this version of iMovie expects a newer Metal feature than the older graphics software has. The report doesn't name the missing feature.

### How SimpleCut avoids it

- It has no custom Metal shaders of its own, which is the step where iMovie failed.
- It tests the graphics in a separate process first, so a driver crash there doesn't take the app down with it.
- If the test fails, it draws the picture with the processor instead. That is slower, but it works.

It isn't only for patched Macs. It should run on any Mac with macOS 13 or later.

### Tested on

| Mac | System |
|---|---|
| MacBook Pro (Retina, 15-inch, Mid 2015), Intel Iris Pro | macOS Sequoia 15, with OpenCore Legacy Patcher |
| Mac with an M5 Pro | macOS 27.2 |

SimpleCut's own checks pass on both.

## Download

Get **SimpleCut.dmg** from the [latest release](../../releases/latest), open it, and drag SimpleCut into Applications. It needs macOS 13 or later.

SimpleCut is not registered with Apple, so macOS blocks it the first time you open it. To allow it:

1. Try to open SimpleCut, then close the warning.
2. Open **System Settings > Privacy & Security**.
3. Scroll down and click **Open Anyway** beside SimpleCut.

The same app works on Apple silicon and Intel Macs. It doesn't need Rosetta.

## What it does

- A library for each project, with icon and list views, filters for video, audio and images, and details about every file
- Watch a file before using it: mark its start and end with I and O, then add it with E or insert it with W
- Moving GIFs, which become video clips when you import them
- Copy files in Finder, or a picture from anywhere, and press ⌘V to put them on the timeline
- Trim, cut, move and copy clips on a timeline, with undo, autosave and backups
- Transitions: dissolves, slides, bounces, wipes, circles and zooms, plus fades
- Titles, picture in picture and green screen
- Colours, crop, rotate, speed and freeze frames
- Photos that zoom and drift, and blurred backgrounds instead of black bars
- Volume lines with points, music that lowers for speech, and voice-over recording
- Landscape, portrait and square export, in 1080p or 4K
- H.264, which plays almost everywhere, or HEVC, which usually makes smaller files

HEVC is offered only if a short trial export works on your Mac. Without HEVC hardware it is very slow: on the 2015 MacBook Pro, a one-minute film takes about 9 minutes in 1080p and 37 minutes in 4K. H.264 is the better choice there.

## Learn it

The [Tutorial](Tutorial) folder has everything for a 50-minute lesson. The last task needs SimpleCut 1.4 or later:

- **Showcase film.mp4**: a one-minute film that shows the main features
- **1 Showcase.simplecut**: the project behind that film
- **2 Practice.simplecut**: an unfinished film with eleven tasks written on the picture
- **Lesson guide.html**: a plan for the teacher, with the answers

The easiest way to get it is to [download SimpleCut-Tutorial.zip](https://github.com/ebobocea/SimpleCut/releases/download/tutorial/SimpleCut-Tutorial.zip). Keep the whole folder together, because the projects need the Files folder beside them.

## Build it yourself

You need Apple's Command Line Tools, but not Xcode. This builds one app for both kinds of Mac and puts SimpleCut.app and SimpleCut.dmg on your Desktop, replacing any already there:

```
zsh build-simplecut.zsh
```

`build-simplecut.zsh` is one file that contains all the source code. After changing anything in `Sources`, run `zsh package.zsh` to make it again.

## Licence

SimpleCut and its tutorial are under the [MIT licence](LICENSE): you may use, change and share them, as long as you keep the copyright notice. The one exception is the narration in the tutorial (the four Voice files, and the speech in the showcase film). It was made with a voice built into macOS, so Apple's terms apply to it.
