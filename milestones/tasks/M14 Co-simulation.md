---
milestone: M14
depends: ["[[M4.5 Plugins]]", "[[M5.1 CAN bus model]]", "[[M11.6 ADC model]]", "[[M11.7 CMPSS and XBAR trips]]"]
---

# M14 Co-simulation

## Scope
Close the loop between the emulated device and an external model of what surrounds it (power stage, sensors, load): the
device outputs (PWM, GPIO, DAC, CAN frames) reach the model, the model's outputs (pin voltages, levels, CAN frames)
reach the device, both advancing on one emulated time base. Sub-milestones M14.1-M14.7.

Layers, each usable without the next:

1. Plugin roles ([[M14.1 Analog input plugin role]], [[M14.2 Output tap roles]]): in-process models, e.g. a plant
   written as a plugin. CAN on the emulated time base ([[M14.7 Scripted CAN traffic]]): scripted nodes in the board
   file, `CAN_NODE` / `CAN_TAP` plugin roles and lockstep CAN inputs/outputs, so far CAN is only a wall-clock host
   bridge.
2. Lockstep session ([[M14.3 Lockstep run mode]]): transport-agnostic API where an external master grants emulated
   time and exchanges timestamped signals with the device. A minimal socket transport ships with it.
3. Standard adapter ([[M14.4 FMI co-simulation adapter]]): the session exposed as a standard co-simulation slave, so
   third-party masters and conformance checkers can drive and verify it. Tool-specific adapters are built the same
   way, outside this milestone.

Signal naming: the session and the tap roles name signals after the traced signals (`epwm1.A`, `gpio.GPIO12`,
`adca.A2`), see `docs/reference/signals.md`.

## Done when
* All of M14.1-M14.7 done, with tutorials ([[M14.5 Plant plugin example and tutorial]], [[M14.6 Co-simulation tutorial]]); `control_loop` regulates a modelled power stage in closed loop, in-process (plugin) and
  through a lockstep master, with identical results.
