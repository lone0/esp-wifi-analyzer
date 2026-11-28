{ boardbattery - L2 native facade over the board's battery monitor
  (esp_board_manager device -> the board's gauge driver -> polled
  readings).

  Board-agnostic by construction: the monitor is brought up through BMGR
  by device name and every reading goes through boardgauge, the per-board
  unit (boards/<BMGR board name>/). Nothing here names a gauge chip.

  Contract:

    uses boardbattery;
    ...
    if TBoardBattery.Start <> ESP_OK then   { BMGR device init, handle kept }
      ...;                                  { optional device: warn and
                                              continue; Read stays invalid }
    if TBoardBattery.Read(soc, current_ma, voltage_mv) = ESP_OK then
      ...;

  - Start is BLOCKING and can take seconds: a gauge driver may program
    its cell profile on first init. Call it from a non-UI task.
  - Start is guarded: a second call returns ESP_ERR_INVALID_STATE.
  - Read is a few bus transactions on the gauge - poll it, do not spin. }

unit boardbattery;

{$mode objfpc}{$H+}
{$modeswitch advancedrecords}

interface

uses
  c_bmgr,      { esp_err_t, esp_board_manager_* }
  boardgauge;  { the per-board gauge adapter }

type
  TBoardBattery = record
  public
    { Initialize the board's battery monitor through BMGR (init_skip in
      the board yaml, so the init is explicit) and keep the handle the
      device returns. On failure the monitor stays unavailable and Read
      reports ESP_ERR_INVALID_STATE. }
    class function Start: esp_err_t; static;

    { One poll: state of charge 0..100, battery current in mA (positive
      = charging), pack voltage in mV. ESP_ERR_INVALID_STATE = not
      started, or no reading this poll. }
    class function Read(out soc, current_ma, voltage_mv: integer): esp_err_t; static;
  end;

implementation

var
  { the gauge driver handle the BMGR device returned; nil until a
    successful Start }
  FHandle: pointer = nil;

class function TBoardBattery.Start: esp_err_t;
begin
  if FHandle <> nil then
    exit(ESP_ERR_INVALID_STATE);
  Result := esp_board_manager_init_device_by_name(BOARD_BATTERY_DEVICE);
  if Result <> ESP_OK then
    exit;
  Result := esp_board_manager_get_device_handle(BOARD_BATTERY_DEVICE, @FHandle);
  if Result <> ESP_OK then
    FHandle := nil;
end;

class function TBoardBattery.Read(out soc, current_ma, voltage_mv: integer): esp_err_t;
begin
  Result := BoardGaugeRead(FHandle, soc, current_ma, voltage_mv);
end;

end.
