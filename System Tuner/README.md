# System Tuner

Advanced hardware tuning utility for the R36H Pro Max handheld console.

## Overview

System Tuner is an advanced system utility designed to provide direct control over hardware performance parameters on RK3326-based handheld devices.

The project focuses on CPU, GPU and RAM frequency and voltage management, with hardware compatibility validation and safeguards designed to minimize configuration risks.

## Hardware Target

- SoC: Rockchip RK3326
- GPU: ARM Mali-G31 MP2
- Memory: 1GB DDR3
- Power Management: RK817 PMIC
- Operating Systems: ArkOS4Clone / dArkOS4Clone

## Features

- CPU frequency and voltage management.
- GPU frequency and voltage management.
- RAM frequency and voltage management.
- CPU governor configuration.
- Hardware compatibility verification.
- DTB and kernel validation.
- Automatic backups and recovery safeguards.
- Built-in hardware stress testing.
- Optimized graphical interface.

## Safety

System Tuner incorporates multiple validation mechanisms, including hardware identification, voltage range validation, compatibility checks and protected DTB modification procedures.

The utility does not modify the kernel, bootloader or ATF.

**Advanced users only.** Incorrect voltage or frequency configurations may cause instability, data corruption or permanent hardware damage.

## Development

**Current development version:** V20

Physical hardware validation is still required for final compatibility certification.

## Distribution

This repository contains project documentation and development information. Source code is not included.

## Disclaimer

Use at your own risk. The developer assumes no responsibility for hardware damage, data loss or system instability resulting from improper configuration or use.
