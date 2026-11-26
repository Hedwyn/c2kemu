# iq_math

Runs the fixed-point (IQmath, IQ24) and float sequences of a rate-limited,
saturated reference and stores every result in the `iq_results` block: `_IQ`
conversion of a small per-call step (double and float paths), `_IQmpy`,
`_IQrmpy`, `_IQrsmpy`, `_IQsat`, `_IQmpyI32`, `_IQdiv`, `_IQtoF`, `fabsf`, and the
accumulation of the step over 23500 calls (one second at 23.5 kHz) in IQ24, in
`float`, and through IQ conversions.
The emulator tests compare the block word for word with the same computations
done on the host (`_IQdiv` within one least significant bit: the library
rounds).

F28004x only (prebuilt `IQmath_fpu32_eabi.lib`).
Inputs are `volatile` globals, so nothing is folded at `-O4`.
