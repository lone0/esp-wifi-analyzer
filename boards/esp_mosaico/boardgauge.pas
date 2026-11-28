{ boardgauge - the ESP-Mosaico battery gauge adapter: the ONE place in
  the project that knows which fuel gauge this board has.

  Every board provides this same unit name and interface under
  boards/<BMGR board name>/; the build puts exactly one of them on the
  unit search path (main/CMakeLists.txt, pas target). Everything above
  it - boardbattery, the UI - stays board- and chip-agnostic.

  This board: the BMGR device "battery_monitor" (esp_mosaico
  board_devices.yaml:29) returns the espressif__bq27220 driver's handle.
  That driver's uint16_t getters have no error return - an I2C failure
  reads back as 0, and a live battery never reports 0 mV, so a zero
  voltage means "no reading this poll". }

unit boardgauge;

{$mode objfpc}{$H+}

interface

uses
  c_bmgr,      { esp_err_t }
  c_bq27220;   { the gauge driver this board's device hands out }

const
  { the BMGR device that owns the gauge on this board }
  BOARD_BATTERY_DEVICE = 'battery_monitor';

{ One poll: state of charge 0..100, battery current in mA (positive =
  charging), pack voltage in mV. ESP_ERR_INVALID_STATE = no reading. }
function BoardGaugeRead(handle: pointer; out soc, current_ma,
  voltage_mv: integer): esp_err_t;

implementation

function BoardGaugeRead(handle: pointer; out soc, current_ma,
  voltage_mv: integer): esp_err_t;
begin
  Result := ESP_ERR_INVALID_STATE;
  soc := 0;
  current_ma := 0;
  voltage_mv := 0;
  if handle = nil then
    exit;
  voltage_mv := bq27220_get_voltage(handle);
  if voltage_mv = 0 then
    exit;
  soc := bq27220_get_state_of_charge(handle);
  current_ma := bq27220_get_current(handle);
  Result := ESP_OK;
end;

end.
