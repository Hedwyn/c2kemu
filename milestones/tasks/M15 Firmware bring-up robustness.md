---
milestone: M15
depends: ["[[M13.6 Debug run control]]", "[[M14.3 Lockstep run mode]]", "[[M14.7 Scripted CAN traffic]]"]
---

# M15 Firmware bring-up robustness

## Scope
Running a production application image that was never written for the emulator (bootloader-launched, symbol-less hex,
operated over CAN, talking to its EEPROM with a polling driver) exposed gaps that are not specific to any one
firmware. Each sub-milestone closes one class of gap, so that such an image runs unmodified, also inside a
co-simulation (M14) where wall-clock host buses are refused.

* [[M15.1 I2C repeat mode conformance]]: a polling I2C driver using repeat mode completes its transactions.
* (Former M15.2, moved to [[M14.7 Scripted CAN traffic]]: CAN in the emulated time domain is a co-simulation role;
  M15 relies on it for applications operated over CAN.)
* [[M15.3 Application start state]] (out of scope for now, demo on `feat/start-state`): starting an image the way a bootloader leaves the device, and getting symbols
  for images that carry none.
* [[M15.4 Fault post-mortem]]: a stop on a fault says how the program got there.
* [[M15.5 TI OTP and factory trims]]: the driver's ADC set-up runs on F28004x (TI-OTP routines and trims).
* [[M15.6 ePWM sync slave event trigger]]: ADC cores triggered by sync-slave ePWMs convert.
* [[M15.7 FMU packing options]]: an FMU needing extra emulator options or plugins is built by `zig build fmu`.
* [[M15.8 I2C read NACK timing]]: no surplus byte after the last byte of a master read.
* [[M15.9 Lockstep analog sampling instants]]: a bound analog input is sampled with the master's value at the conversion instant.
* [[M15.10 Reference limit and ramp conformance]]: a regulator's current limit and reference ramp act as commanded in a co-simulation.
* [[M15.11 Synchronous bridge plant example]]: a plant with complementary gates and dead time.
* [[M15.12 F28004x one-bank OTP mapping]]: images start on F280041.
* [[M15.13 Example plant solver robustness]]: the example plants run over the parameter range of a user's stage.
* [[M15.15 Driver read of unmapped OTP on one-bank parts]]: images with the legacy ADC trim read run on F280041.
* [[M15.16 Board-defined analog input scaling]]: analog stimuli in the unit of the quantity, with the divider/sense scaling defined in the board file.
* [[M15.17 Example plant initial state]]: plants start from a chosen output voltage or behind a stiff source.

Order: M15.1, M15.3 are independent; M15.4 first helps finding the next gap, so it can go first.

## Done when
* M15.1, M15.4 and [[M14.7 Scripted CAN traffic]] done; an application image that reads its settings from an I2C EEPROM, is started as a
  bootloader would, and is commanded over CAN, runs in a lockstep / FMI co-simulation with no source change.
