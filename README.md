# SimpleCut

A simple video editor for the Mac, written in Swift with Apple's own frameworks and nothing else. It is made to run well on older Intel laptops.

![SimpleCut with the showcase project open](screenshot.jpg)

## Why it exists

SimpleCut was made for one situation: an older MacBook Pro that Apple no longer supports, upgraded to macOS Sequoia with [OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher). The upgrade worked, but iMovie kept crashing because of the graphics drivers. The laptop was still good enough to edit video, so it needed an editor that didn't depend on those drivers behaving perfectly.

The Mac it was designed for:

| | |
|---|---|
| **Model** | MacBook Pro (Retina, 15-inch, Mid 2015) |
| **Processor** | 2.2 GHz quad-core Intel Core i7 |
| **Graphics** | Intel Iris Pro, 1536 MB |
| **Memory** | 16 GB |
| **System** | macOS Sequoia 15, installed with OpenCore Legacy Patcher |

How SimpleCut copes with unreliable graphics:

- It tests the graphics in a separate process first, so a driver crash there doesn't take the app down with it.
- If the test fails, it draws the picture with the processor instead. That is slower, but it works.
- It uses no custom graphics code (Metal shaders) of its own.

It isn't only for patched Macs. It should run on any Mac with macOS 13 or later.

## Download

Get **SimpleCut.dmg** from the [latest release](../../releases/latest), open it, and drag SimpleCut into Applications. It needs macOS 13 or later.

SimpleCut is not registered with Apple, so macOS blocks it the first time you open it. To allow it:

1. Try to open SimpleCut, then close the warning.
2. Open **System Settings > Privacy & Security**.
3. Scroll down and click **Open Anyway** beside SimpleCut.

It is built for Intel. On a Mac with Apple silicon it runs through Rosetta, which macOS may offer to install.

## What it does

- Trim, cut, move and copy clips on a timeline, with undo, autosave and backups
- Dissolves, slides and fades
- Titles, picture in picture and green screen
- Colours, crop, rotate, speed and freeze frames
- Photos that zoom and drift, and blurred backgrounds instead of black bars
- Volume lines with points, music that lowers for speech, and voice-over recording
- Landscape, portrait and square export

## Learn it

The [Tutorial](Tutorial) folder has everything for a 45-minute lesson:

- **Showcase film.mp4**: a one-minute film that shows the main features
- **1 Showcase.simplecut**: the project behind that film
- **2 Practice.simplecut**: an unfinished film with ten tasks written on the picture
- **Lesson guide.html**: a plan for the teacher, with the answers

The easiest way to get it is **SimpleCut-Tutorial.zip** from the [latest release](../../releases/latest). Keep the whole folder together, because the projects need the Files folder beside them.

## Build it yourself

You need Apple's Command Line Tools, but not Xcode. This puts SimpleCut.app and SimpleCut.dmg on your Desktop, replacing any already there:

```
zsh build-simplecut.zsh
```

`build-simplecut.zsh` is one file that contains all the source code. After changing anything in `Sources`, run `zsh package.zsh` to make it again.

## Licence

SimpleCut and its tutorial are under the [MIT licence](LICENSE): you may use, change and share them, as long as you keep the copyright notice. The one exception is the narration in the tutorial (the four Voice files, and the speech in the showcase film). It was made with a voice built into macOS, so Apple's terms apply to it.
