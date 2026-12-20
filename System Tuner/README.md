# System Tuner

**Advanced Hardware Configuration Utility for the R36H Pro Max**

System Tuner is a hardware configuration and performance management utility developed specifically for the R36H Pro Max handheld console, based on the Rockchip RK3326 platform.

The project provides an integrated interface for managing hardware operating parameters, including CPU, GPU and RAM configuration. Its primary objective is to give users greater control over hardware behavior through an accessible interface while incorporating compatibility checks and safety mechanisms.

---

## Interface Preview

The following screenshots demonstrate the application's interface and its hardware configuration workflow.

### Main Interface

The main screen provides access to the application's configuration and hardware management features.

![System Tuner Main Interface](assets/screenshots/main-interface.png)

### Component Selection

The component selection screen provides access to the available hardware configuration sections.

![Component Selection](assets/screenshots/component-selection.png)

### RAM Tuning

The RAM configuration interface demonstrates the parameter management layout, including the presentation of hardware operating values.

![RAM Tuning](assets/screenshots/ram-tuning.png)

---

## Key Features

- **CPU Configuration:** Management of processor operating parameters, including frequency and voltage settings.
- **GPU Configuration:** Dedicated configuration interface for graphics processing parameters.
- **RAM Configuration:** Memory operating parameter management.
- **Hardware Detection:** Identification and validation of supported hardware configurations.
- **Compatibility Checks:** Verification of relevant system information before applying configuration changes.
- **Safety Mechanisms:** Validation procedures and safeguards designed to reduce the risk of invalid configurations.
- **Graphical Interface:** Integrated interface designed for the R36H Pro Max display and navigation controls.

---

## Hardware Platform

| Component | Specification |
|---|---|
| Device | R36H Pro Max |
| SoC | Rockchip RK3326 |
| GPU | ARM Mali-G31 MP2 |
| Memory | 1 GB DDR3 |
| PMIC | Rockchip RK817 |
| Display | 1024 × 768 |

## Software Compatibility

System Tuner is developed for the R36H Pro Max software environment, with a focus on ArkOS-based firmware configurations.

Compatibility may vary depending on firmware versions, kernel configuration, device tree configuration and hardware revisions.

---

## Installation

System Tuner supports installation through the EmulationStation Ports directory.

### Installation Steps

1. Download the latest `System Tuner.sh` file from this repository.
2. Transfer the script to your device.
3. Place the file in the following directory:

```text
/roms/ports/
```

4. Ensure the script has executable permissions:

```bash
chmod +x "/roms/ports/System Tuner.sh"
```

**Note:** Adding executable permissions is generally not necessary when the firmware launches scripts through an interpreter. However, applying this permission is recommended to ensure direct execution compatibility.

5. Restart EmulationStation or refresh the Ports game list if necessary.
6. Launch **System Tuner** from the Ports section.

### Alternative Installation

The application can also be placed in `/opt/system/` for direct system-level access, provided an appropriate launch method is configured.

---

## Safety and Technical Considerations

System Tuner provides access to low-level hardware operating parameters. Changes to frequency and voltage configurations can affect system stability, power consumption and component temperatures.

Users should:

- Understand the implications of frequency and voltage adjustments.
- Avoid applying unsupported hardware configurations.
- Preserve original configuration files before making modifications.
- Test configuration changes carefully.
- Maintain a recoverable system backup.

Incorrect configurations may result in system instability, boot failures or hardware damage.

**Use this software at your own risk.**

---

## Open Source

System Tuner is an open-source project. Its source code is publicly available to encourage transparency, technical review, collaboration and further development within the handheld gaming community.

Contributions, bug reports and technical feedback are welcome.

---

## Project Development

System Tuner is continuously developed and improved, with a focus on reliability, hardware compatibility, interface consistency and performance.

Version history and development updates are documented in the project repository.

---

## Disclaimer

System Tuner is an independent community-developed project. It is not affiliated with, endorsed by or officially supported by Rockchip or the manufacturers of the R36H Pro Max.

All trademarks and product names belong to their respective owners.
