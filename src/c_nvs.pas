{ c_nvs - ESP-IDF NVS C ABI bindings (nvs.h), following the same L1
  convention as c_wifi.pas. Constants and handle size are compile-time
  verified against the project's IDF nvs.h in wifi_cfg_shim.c. }

unit c_nvs;

{$mode objfpc}{$H+}
{$linklib nvs_flash}

interface

uses
  c_bmgr;  { esp_err_t, cint }

const
  NVS_READONLY  = 0;
  NVS_READWRITE = 1;

  ESP_ERR_NVS_NOT_FOUND = $1102;

type
  Tnvs_handle_t = longword;
  Pnvs_handle_t = ^Tnvs_handle_t;
  PSizeUInt = ^PtrUInt;

function nvs_open(namespace_name: PChar; open_mode: cint;
  out_handle: Pnvs_handle_t): esp_err_t; cdecl; external;
function nvs_get_blob(handle: Tnvs_handle_t; key: PChar;
  out_value: pointer; len_ptr: PSizeUInt): esp_err_t; cdecl; external;
function nvs_set_blob(handle: Tnvs_handle_t; key: PChar;
  value: pointer; len: PtrUInt): esp_err_t; cdecl; external;
function nvs_erase_key(handle: Tnvs_handle_t; key: PChar): esp_err_t; cdecl; external;
function nvs_commit(handle: Tnvs_handle_t): esp_err_t; cdecl; external;
procedure nvs_close(handle: Tnvs_handle_t); cdecl; external;

implementation

end.
