# Connect another simulator

A simulator that can step a device model can run the emulated firmware: it needs
an **adapter** that maps its own notion of a step onto the lockstep session.
The session has no knowledge of any simulator; the socket transport of the
emulator, the FMU, and the Python master of the
[tutorial](../tutorials/co-simulation.md) are adapters of this kind. Contract
and frames: [Lockstep session](../reference/lockstep.md).

## What an adapter implements

1. **Bindings.** Choose the signals in the `[lockstep]` section of the board
   file: the inputs the simulator drives (`analog.<pin>`, `gpio.GPIO<n>`) and
   the outputs it receives. After the `hello` / `bindings` exchange the adapter
   knows the names, kinds and order, and maps them to the ports of the
   simulator's block. The analog inputs are traced signals (`analog.A2`): list
   them in `--vcd_signals`, `--plot` or the UI's `preloaded_signals` to see the
   plant's quantities next to the gates, without a second viewer.
2. **Time.** Keep emulated time in integer picoseconds. A simulator that counts
   in floating-point seconds converts at one place and rounds to the nearest
   picosecond; doubles are exact to the picosecond up to about 2.5 hours.
3. **A step is one `advance`.** At each step of the simulator, send
   `advance(t + h)` with the input changes since the previous step, and use the
   reported time (at or after the grant) as the new device time, not `t + h`.
4. **Inputs.** Stamp each change at the time the simulator's value starts to hold,
   never earlier than the device time. Voltages are zero-order hold; give the
   slope when the simulator knows the derivative at the stamp.
5. **Outputs.** The reply carries each change of a logic signal with its exact
   time, and the last value of a real signal. A simulator that handles events
   inside a step should receive them at their time; one that exchanges values
   only at step ends receives the level at the end of the step, and loses the
   edges inside the step.
6. **End of run.** Handle the `end` frame (stop reason), `error` frames and the
   disconnect of the emulator: report them to the simulator as the end of the
   simulation or an error. Send `bye` when the simulation ends before the device.

## Packing the device as an FMU

For a simulator that imports FMI 3 co-simulation FMUs, `zig build fmu` packs the
firmware, the board file and the emulator. Emulator options the firmware needs
(`--boot`, `--load`) go through `-Dfmu_emulator_args`, one argument per
occurrence, and the plugins of the board's participants through `-Dplugin`; both
apply to the emulator inside the FMU. See [FMI co-simulation](../reference/fmi.md#building-the-fmu).

## What the simulator must accept

* **One step of latency.** The device reacts to the inputs of a step during that
  step and the simulator learns of it afterwards. The step is chosen by the
  simulator; see the pitfalls of the tutorial for the effect.
* **No rollback.** The device cannot be restored to an earlier time: a simulator
  that rejects steps and retries them, or that iterates inside a step, needs
  its step under control (fixed-step solver, or the device block outside the
  iterated part).
* **Determinism.** Use the same step sequence and the same inputs: the run is
  bit-identical whatever the host load. Nothing depends on the wall clock.
* **Cost.** One round trip per step: choose the step from the plant accuracy and
  the control period of the firmware, not smaller.

## Checking an adapter

Run the adapter on `control_loop` with a plant of your own and compare with the
in-process plant: the first PWM edge and the trip of a short circuit should
agree to a fraction of a control period, and the duty to about 1 %
([tutorial, section 5](../tutorials/co-simulation.md#5-check-against-the-in-process-plant)).
Fault cases to check: a master that stops responding (the emulator ends with
`grant_timeout`), a stamp in the past (error frame 5), an unknown input name.
