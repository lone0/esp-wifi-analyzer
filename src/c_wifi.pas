{ c_wifi - app-side L1 binding for esp_wifi scan (the esp-units.pas
  submodule is used frozen: business bindings live in this project, the
  submodule's L1 grammar is followed - cdecl; external, C names kept).

  IDF-version-dependent structs (wifi_init_config_t, wifi_scan_config_t,
  wifi_ap_record_t) are translated at the C ABI boundary in wifi_cfg_shim.c
  against the project's own ESP-IDF headers into the stable, padding-free
  TWaApRecord (44 bytes, all 1-byte fields), avoiding brittle manual
  offset arithmetic across IDF upgrades. }

unit c_wifi;

{$mode objfpc}{$H+}
{$linklib esp_wifi}
{$linklib pp}
{$linklib net80211}
{$linklib phy}
{$linklib esp_coex}
{$linklib coexist}
{$linklib core}
{$linklib espnow}
{$linklib mesh}
{$linklib esp_event}
{$linklib nvs_flash}
{$linklib wpa_supplicant}

interface

uses
  c_bmgr;  { esp_err_t scalar alias }

const
  WIFI_SECOND_CHAN_NONE = 0;
  WIFI_SECOND_CHAN_ABOVE = 1;
  WIFI_SECOND_CHAN_BELOW = 2;

  WIFI_MODE_STA = 1;       { wifi_mode_t (esp_wifi_types_generic.h) }
  WIFI_STORAGE_RAM = 1;

  { nvs.h error codes (ESP_ERR_NVS_BASE 0x1100 + offset) }
  ESP_ERR_NVS_NO_FREE_PAGES = $110D;
  ESP_ERR_NVS_NEW_VERSION_FOUND = $1110;

type
  TBssid = array[0..5] of byte;

  { Matches wa_ap_record_t in wifi_cfg_shim.c (44 B, all 1-byte fields). }
  PWaApRecord = ^TWaApRecord;
  TWaApRecord = packed record
    bssid: TBssid;
    ssid: array[0..32] of byte;
    primary: byte;
    second_chan: byte;     { 0=none, 1=above, 2=below }
    rssi: shortint;
    width_mhz: byte;       { 20, 40, 80, 160 }
    authmode: byte;
  end;

function ApRecordSsid(const rec: TWaApRecord): string;

{ --- esp_wifi API (esp_wifi.h) & stable ABI shims (wifi_cfg_shim.c) --- }
function wifi_default_init_config: pointer; cdecl; external;
function wa_wifi_scan_start_all: esp_err_t; cdecl; external;
function wa_wifi_scan_get_ap_records(num: pointer; records: PWaApRecord): esp_err_t; cdecl; external;
function esp_event_loop_create_default: esp_err_t; cdecl; external;
function esp_wifi_init(cfg: pointer): esp_err_t; cdecl; external;
function esp_wifi_set_storage(storage: cint): esp_err_t; cdecl; external;
function esp_wifi_set_mode(mode: cint): esp_err_t; cdecl; external;
function esp_wifi_set_country_code(country: PChar; ieee80211d: byte): esp_err_t; cdecl; external;
function esp_wifi_start: esp_err_t; cdecl; external;
{ esp_wifi_stop is registered as a shutdown handler by wifi_default.c when
  WiFi goes through esp_wifi_init_default - this app drives init/start
  directly, so it registers its own (see wifi_analyzer.pas): a soft
  restart with the radio still up leaves the PHY/modem domain powered and
  breaks the ROM bootloader's USB enumeration on this hub chain. }
function esp_wifi_stop: esp_err_t; cdecl; external;
function esp_wifi_scan_get_ap_num(num: pointer): esp_err_t; cdecl; external;
function esp_wifi_clear_ap_list: esp_err_t; cdecl; external;

{ --- NVS (esp_wifi_init requires it for PHY calibration data) --- }
function nvs_flash_init: esp_err_t; cdecl; external;
function nvs_flash_erase: esp_err_t; cdecl; external;

{ --- esp_timer (monotonic microseconds; the store stamps come from it) --- }
function esp_timer_get_time: int64; cdecl; external;

implementation

function ApRecordSsid(const rec: TWaApRecord): string;
var
  i: integer;
begin
  { 33 bytes, possibly without a NUL terminator }
  SetLength(Result, 0);
  for i := 0 to 32 do
  begin
    if rec.ssid[i] = 0 then
      break;
    Result := Result + chr(rec.ssid[i]);
  end;
end;

end.
