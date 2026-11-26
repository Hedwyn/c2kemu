// SPDX-License-Identifier: LGPL-3.0-only
// @date: 23.11.2026
// @author: Baptiste Pestourie
within;
model BuckPlant
  "Three-phase interleaved buck stage for control_loop: gate inputs, current sense output"
  import Modelica.Electrical.Analog;

  parameter Modelica.Units.SI.Voltage Vin = 24 "Input voltage";
  parameter Modelica.Units.SI.Inductance L = 220e-6 "Inductance of each phase";
  parameter Modelica.Units.SI.Capacitance C = 470e-6 "Output capacitance";
  parameter Modelica.Units.SI.Resistance R = 1 "Load";
  parameter Modelica.Units.SI.Voltage senseOffset = 1.70 "Sense voltage at zero current";
  parameter Real senseGain(unit = "V/A") = 0.1 "Sense volts per amp of total output current";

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
  // Diode parameters that are not what they look like: R is a resistor in parallel with
  // the junction (left at its 1e8 ohm default: a few mohm there short-circuits the
  // switch), and the exponential is continued linearly beyond v = Maxexp * Vt (default
  // 15, 0.6 V: a 1.2 ohm diode above that), hence Maxexp = 30.
  Analog.Semiconductors.Diode diode1(Ids = 1e-8, Vt = 0.04, Maxexp = 30);
  Analog.Semiconductors.Diode diode2(Ids = 1e-8, Vt = 0.04, Maxexp = 30);
  Analog.Semiconductors.Diode diode3(Ids = 1e-8, Vt = 0.04, Maxexp = 30);
  Analog.Basic.Inductor inductor1(L = L, i(start = 0, fixed = true));
  Analog.Basic.Inductor inductor2(L = L, i(start = 0, fixed = true));
  Analog.Basic.Inductor inductor3(L = L, i(start = 0, fixed = true));
  Analog.Sensors.CurrentSensor current1;
  Analog.Sensors.CurrentSensor current2;
  Analog.Sensors.CurrentSensor current3;
  // Keeps the switching nodes defined while both devices of a phase are off.
  Analog.Basic.Resistor leak1(R = 1e4);
  Analog.Basic.Resistor leak2(R = 1e4);
  Analog.Basic.Resistor leak3(R = 1e4);
  Analog.Basic.Capacitor capacitor(C = C, v(start = 0, fixed = true));
  Analog.Basic.Resistor load(R = R);
  Analog.Sensors.VoltageSensor voltage;
equation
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
