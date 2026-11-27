// SPDX-License-Identifier: LGPL-3.0-only
// @date: 23.11.2026
// @author: Baptiste Pestourie
within;
model BuckPlant
  "Three-phase interleaved buck stage for control_loop: gate inputs, current sense output"
  // Supported range (open-loop PWM, no solver failure): Vin from 12 to 800 V, L from 22 to
  // 600 uH, any load.
  import Modelica.Electrical.Analog;

  parameter Modelica.Units.SI.Voltage Vin = 24 "Input voltage";
  parameter Modelica.Units.SI.Inductance L = 220e-6 "Inductance of each phase";
  parameter Modelica.Units.SI.Capacitance C = 470e-6 "Output capacitance";
  parameter Modelica.Units.SI.Resistance R = 1 "Load";
  parameter Modelica.Units.SI.Voltage senseOffset = 1.70 "Sense voltage at zero current";
  parameter Real senseGain(unit = "V/A") = 0.1 "Sense volts per amp of total output current";
  parameter Modelica.Units.SI.Voltage Vout0 = 0 "Initial output voltage";
  parameter Modelica.Units.SI.Voltage Vbat = 0 "Voltage of the source behind Rbat on the output";
  parameter Modelica.Units.SI.Resistance Rbat = 1e9 "Series resistance of that source, 1e9 is an open circuit, must be above 0";

  Modelica.Blocks.Interfaces.BooleanInput gate1 "High-side gate of phase 1 (GPIO0)";
  Modelica.Blocks.Interfaces.BooleanInput gate2 "High-side gate of phase 2 (GPIO2)";
  Modelica.Blocks.Interfaces.BooleanInput gate3 "High-side gate of phase 3 (GPIO4)";
  Modelica.Blocks.Interfaces.RealOutput sense(unit = "V") "Current sense, the ADC input";
  Modelica.Blocks.Interfaces.RealOutput vout(unit = "V") "Output voltage";

protected
  Analog.Sources.ConstantVoltage supply(V = Vin);
  Analog.Basic.Ground ground;
  Analog.Ideal.IdealClosingSwitch switch1(Ron = 5e-3, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch switch2(Ron = 5e-3, Goff = 1e-6);
  Analog.Ideal.IdealClosingSwitch switch3(Ron = 5e-3, Goff = 1e-6);
  // Piecewise linear diode (knee voltage, on resistance, off conductance). The exponential
  // Semiconductors.Diode has a slope of millions of siemens in its linear continuation and
  // makes CVODE fail its error test at the switching instants above a few tens of volts.
  Analog.Ideal.IdealDiode diode1(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode diode2(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  Analog.Ideal.IdealDiode diode3(Ron = 20e-3, Goff = 1e-6, Vknee = 0.65);
  // CVODE scales its absolute tolerance by `nominal`: with the default 1, the current of a
  // phase that starts at zero is held to a step far too fine for a stage above a few tens
  // of volts, and the solver gives up right after a gate edge (`fmi2DoStep` status fatal).
  // Nominal values: 10 A for the inductor currents, `Vin` for the capacitor voltage.
  Analog.Basic.Inductor inductor1(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Basic.Inductor inductor2(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Basic.Inductor inductor3(L = L, i(start = 0, fixed = true, nominal = 10));
  Analog.Sensors.CurrentSensor current1;
  Analog.Sensors.CurrentSensor current2;
  Analog.Sensors.CurrentSensor current3;
  // Keeps the switching nodes defined while both devices of a phase are off.
  Analog.Basic.Resistor leak1(R = 1e4);
  Analog.Basic.Resistor leak2(R = 1e4);
  Analog.Basic.Resistor leak3(R = 1e4);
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
  connect(supply.p, switch1.p);
  connect(supply.p, switch2.p);
  connect(supply.p, switch3.p);
  connect(supply.n, ground.p);
  connect(switch1.n, diode1.n);
  connect(switch2.n, diode2.n);
  connect(switch3.n, diode3.n);
  connect(diode1.p, ground.p);
  connect(diode2.p, ground.p);
  connect(diode3.p, ground.p);
  connect(switch1.n, inductor1.p);
  connect(switch2.n, inductor2.p);
  connect(switch3.n, inductor3.p);
  connect(inductor1.n, current1.p);
  connect(inductor2.n, current2.p);
  connect(inductor3.n, current3.p);
  connect(current1.n, capacitor.p);
  connect(current2.n, capacitor.p);
  connect(current3.n, capacitor.p);
  connect(capacitor.p, load.p);
  connect(capacitor.n, ground.p);
  connect(load.n, ground.p);
  connect(voltage.p, capacitor.p);
  connect(voltage.n, ground.p);
  connect(switch1.n, leak1.p);
  connect(switch2.n, leak2.p);
  connect(switch3.n, leak3.p);
  connect(leak1.n, ground.p);
  connect(leak2.n, ground.p);
  connect(leak3.n, ground.p);
  switch1.control = gate1;
  switch2.control = gate2;
  switch3.control = gate3;
  sense = senseOffset + senseGain * (current1.i + current2.i + current3.i);
  vout = voltage.v;
end BuckPlant;
