// SPDX-License-Identifier: LGPL-3.0-only
// @date: 26.11.2026
// @author: Baptiste Pestourie
within;
model BuckPlantSync
  "Three-phase synchronous buck for control_loop: high and low gate inputs, per-phase currents"
  // Supported range (open-loop PWM, no solver failure): Vin from 12 to 800 V, L from 22 to
  // 600 uH, any load.
  import Modelica.Electrical.Analog;

  parameter Modelica.Units.SI.Voltage Vin = 24 "Input voltage";
  parameter Modelica.Units.SI.Inductance L = 220e-6 "Inductance of each phase";
  parameter Modelica.Units.SI.Capacitance C = 470e-6 "Output capacitance";
  parameter Modelica.Units.SI.Resistance R = 1 "Load";
  parameter Modelica.Units.SI.Resistance Ron = 5e-3 "On resistance of each switch";
  parameter Modelica.Units.SI.Resistance Rdcr = 100e-3 "Series resistance of each inductor";
  parameter Modelica.Units.SI.Voltage senseOffset = 1.70 "Sense voltage at zero current";
  parameter Real senseGain(unit = "V/A") = 0.1 "Sense volts per amp of total output current";
  parameter Modelica.Units.SI.Voltage Vout0 = 0 "Initial output voltage";
  parameter Modelica.Units.SI.Voltage Vbat = 0 "Voltage of the source behind Rbat on the output";
  parameter Modelica.Units.SI.Resistance Rbat = 1e9 "Series resistance of that source, 1e9 is an open circuit, must be above 0";

  Modelica.Blocks.Interfaces.BooleanInput gate1 "High-side gate of phase 1 (GPIO0)";
  Modelica.Blocks.Interfaces.BooleanInput gate2 "High-side gate of phase 2 (GPIO2)";
  Modelica.Blocks.Interfaces.BooleanInput gate3 "High-side gate of phase 3 (GPIO4)";
  Modelica.Blocks.Interfaces.BooleanInput gateLow1 "Low-side gate of phase 1 (GPIO1)";
  Modelica.Blocks.Interfaces.BooleanInput gateLow2 "Low-side gate of phase 2 (GPIO3)";
  Modelica.Blocks.Interfaces.BooleanInput gateLow3 "Low-side gate of phase 3 (GPIO5)";
  Modelica.Blocks.Interfaces.RealOutput sense(unit = "V") "Current sense of the total current, the ADC input";
  Modelica.Blocks.Interfaces.RealOutput vout(unit = "V") "Output voltage";
  Modelica.Blocks.Interfaces.RealOutput il1(unit = "A") "Current of phase 1, negative when it flows back to the input";
  Modelica.Blocks.Interfaces.RealOutput il2(unit = "A") "Current of phase 2";
  Modelica.Blocks.Interfaces.RealOutput il3(unit = "A") "Current of phase 3";

protected
  Analog.Sources.ConstantVoltage supply(V = Vin);
  Analog.Basic.Ground ground;
  Analog.Ideal.IdealClosingSwitch high1(Ron = Ron, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch high2(Ron = Ron, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch high3(Ron = Ron, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch low1(Ron = Ron, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch low2(Ron = Ron, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch low3(Ron = Ron, Goff = 1e-6);
  // Body diodes: the low one carries a positive current in the dead time, the high one a
  // negative current (the phase then pushes charge back into the input). Piecewise linear
  // (knee voltage, on resistance, off conductance): the exponential Semiconductors.Diode has
  // a slope of millions of siemens in its linear continuation and makes CVODE fail its error
  // test at the switching instants above a few tens of volts.
  Analog.Ideal.IdealDiode highDiode1(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode highDiode2(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode highDiode3(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode lowDiode1(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode lowDiode2(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode lowDiode3(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  // CVODE scales its absolute tolerance by `nominal`: with the default 1, the current of a
  // phase that starts at zero is held to a step far too fine for a stage above a few tens
  // of volts, and the solver gives up right after a gate edge (`fmi2DoStep` status fatal).
  // Nominal values: 10 A for the inductor currents, `Vin` for the capacitor voltage.
  Analog.Basic.Inductor inductor1(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Basic.Inductor inductor2(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Basic.Inductor inductor3(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Basic.Resistor dcr1(R = Rdcr);
  Analog.Basic.Resistor dcr2(R = Rdcr);
  Analog.Basic.Resistor dcr3(R = Rdcr);
  Analog.Sensors.CurrentSensor current1;
  Analog.Sensors.CurrentSensor current2;
  Analog.Sensors.CurrentSensor current3;
  Analog.Basic.Capacitor capacitor(C = C, v(start = Vout0, fixed = true, nominal = Vin));
  Analog.Basic.Resistor load(R = R);
  Analog.Sensors.VoltageSensor voltage;
  // Battery or bus held by other equipment. Always built in (a conditional component would
  // fix Rbat at build time); the default Rbat makes it an open circuit.
  Analog.Sources.ConstantVoltage battery(V = Vbat);
  Analog.Basic.Resistor batteryResistor(R = Rbat);
equation
  connect(battery.p, batteryResistor.p);
  connect(batteryResistor.n, capacitor.p);
  connect(battery.n, ground.p);
  // Switching node of each phase: high1.n, low1.p, both diodes and the inductor.
  connect(supply.p, high1.p);
  connect(supply.p, high2.p);
  connect(supply.p, high3.p);
  connect(supply.p, highDiode1.n);
  connect(supply.p, highDiode2.n);
  connect(supply.p, highDiode3.n);
  connect(supply.n, ground.p);
  connect(high1.n, low1.p);
  connect(high2.n, low2.p);
  connect(high3.n, low3.p);
  connect(high1.n, highDiode1.p);
  connect(high2.n, highDiode2.p);
  connect(high3.n, highDiode3.p);
  connect(high1.n, lowDiode1.n);
  connect(high2.n, lowDiode2.n);
  connect(high3.n, lowDiode3.n);
  connect(high1.n, inductor1.p);
  connect(high2.n, inductor2.p);
  connect(high3.n, inductor3.p);
  connect(low1.n, ground.p);
  connect(low2.n, ground.p);
  connect(low3.n, ground.p);
  connect(lowDiode1.p, ground.p);
  connect(lowDiode2.p, ground.p);
  connect(lowDiode3.p, ground.p);
  connect(inductor1.n, dcr1.p);
  connect(dcr1.n, current1.p);
  connect(inductor2.n, dcr2.p);
  connect(dcr2.n, current2.p);
  connect(inductor3.n, dcr3.p);
  connect(dcr3.n, current3.p);
  connect(current1.n, capacitor.p);
  connect(current2.n, capacitor.p);
  connect(current3.n, capacitor.p);
  connect(capacitor.p, load.p);
  connect(capacitor.n, ground.p);
  connect(load.n, ground.p);
  connect(voltage.p, capacitor.p);
  connect(voltage.n, ground.p);
  high1.control = gate1;
  high2.control = gate2;
  high3.control = gate3;
  low1.control = gateLow1;
  low2.control = gateLow2;
  low3.control = gateLow3;
  il1 = current1.i;
  il2 = current2.i;
  il3 = current3.i;
  sense = senseOffset + senseGain * (il1 + il2 + il3);
  vout = voltage.v;
end BuckPlantSync;
