# File Manager

An advanced file management utility designed for the R36H Pro Max, combining essential file operations and integrated tools in a unified graphical interface.

## Interface Preview

### Home Screen
![Home Screen](assets/screenshots/home-screen.png)

### File Search
![Search](assets/screenshots/search.png)

### File Compression
![Compress](assets/screenshots/compress.png)

### Keyboard Rename
![Keyboard Rename](assets/screenshots/keyboard-rename.png)

### Text Editor
![Text Editor](assets/screenshots/text-editor.png)

### Music Player
![Music Player](assets/screenshots/music-player.png)

### Video Player
![Video Player](assets/screenshots/video-player.png)

## Key Features

- **File Management:** Browse directories and manage files through an integrated graphical interface.
- **File Operations:** Copy, move, rename, delete, and replace files.
- **Folder Management:** Create directories and handle folder operations.
- **File Search:** Locate files and directories through the integrated search function.
- **File Compression:** Compress files and folders directly from the application.
- **Virtual Keyboard:** Integrated keyboard for file renaming and text input.
- **Text Editor:** View and edit text files.
- **Music Player:** Integrated audio playback.
- **Video Player:** Integrated video playback.
- **Root Access:** Supports system-level file management and access to protected directories.
- **User Interface:** Context menus, confirmation dialogs, and notifications for a consistent experience.

## Hardware Platform

| Component | Specification |
|---|---|
| Device | R36H Pro Max |
| Display | 4-inch, 1024 × 768 |
| Processor | Rockchip RK3326 |
| Memory | 1 GB DDR3 |
| Operating System | ArkOS-based firmware |

## Software Compatibility

Designed for the R36H Pro Max running ArkOS-based firmware.

The application is intended to operate within the existing system environment and uses the device's available utilities for file operations and integrated functionality.

## Installation

1. Download `File Manager.sh` from this repository.
2. Copy the script to the device's `/roms/ports/` directory.
3. Refresh or restart EmulationStation.
4. Launch **File Manager** from the Ports section.

### Executable Permissions

In most cases, manually setting executable permissions is not necessary when the firmware launches shell scripts through an interpreter.

However, ensuring executable permissions is recommended for compatibility with direct execution:

```bash
chmod +x "/roms/ports/File Manager.sh"
```

Alternatively, the script can be placed in `/opt/system/` and launched through the appropriate system menu or shortcut.

## Open Source

The source code is publicly available in this repository for inspection and further development.

## Project Development

This project was developed specifically for the R36H Pro Max, with a focus on usability, functionality, and integration with the existing firmware environment.

## Disclaimer

This software is provided as-is, without any warranty. Use it at your own risk. Always exercise caution when modifying or deleting system files, especially when operating with root privileges.
