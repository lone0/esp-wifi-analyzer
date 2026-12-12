{ filterstore - sole entry point for persisting and restoring TApFilter
  in ESP-IDF NVS (namespace 'wa_cfg', key 'ap_filter').
  APStore never accesses storage; UI calls FilterStoreApply / FilterStoreClear
  so RAM and NVS remain consistent.

  Binary blob format v1 (little-endian):
    u16   version = 1
    u8    rssi_floor            Ord(TRssiFloor)
    u16   ssid_count            0..64
          ssid_count * [ u8 len (0..32), len bytes of SSID ]
    u16   bssid_count           0..64
          bssid_count * 6 bytes BSSID
  Invariant: ssid_count = 0 or bssid_count = 0. }

unit filterstore;

{$mode objfpc}{$H+}

interface

uses
  apstore;

const
  FILTER_BLOB_VERSION = 1;
  FILTER_NVS_NS: PChar = 'wa_cfg';
  FILTER_NVS_KEY: PChar = 'ap_filter';

type
  TFilterBlob = array of byte;

{ Pure codec (unit-testable on host without NVS) }
function FilterEncodeBlob(const f: TApFilter; out blob: TFilterBlob): boolean;
function FilterDecodeBlob(const blob: TFilterBlob; out f: TApFilter): boolean;

{ NVS lifecycle: Load must run after ScannerInit (nvs_flash_init) and
  before ScannerStart (before scan #1 allocates palette slots). }
procedure FilterStoreLoad;
procedure FilterStoreApply(const f: TApFilter);
procedure FilterStoreClear;

implementation

uses
  c_bmgr, c_nvs;

const
  TAGmsg = 'FILTER';

procedure WriteU16LE(var buf: TFilterBlob; var pos: integer; v: word);
begin
  buf[pos] := byte(v and $FF);
  buf[pos + 1] := byte((v shr 8) and $FF);
  Inc(pos, 2);
end;

function ReadU16LE(const buf: TFilterBlob; var pos: integer; out v: word): boolean;
begin
  if pos + 2 > Length(buf) then
    exit(False);
  v := word(buf[pos]) or (word(buf[pos + 1]) shl 8);
  Inc(pos, 2);
  Result := True;
end;

function FilterEncodeBlob(const f: TApFilter; out blob: TFilterBlob): boolean;
var
  i, k, total_len, pos, slen: integer;
begin
  blob := nil;
  if (Length(f.ssids) > 0) and (Length(f.bssids) > 0) then
    exit(False);
  if (Length(f.ssids) > AP_FILTER_MAX_ITEMS) or
     (Length(f.bssids) > AP_FILTER_MAX_ITEMS) then
    exit(False);

  { Header: u16 version + u8 rssi_floor + u16 ssid_count + u16 bssid_count = 7 B }
  total_len := 7;
  for i := 0 to Length(f.ssids) - 1 do
  begin
    slen := Length(f.ssids[i]);
    if slen > 32 then
      exit(False);
    Inc(total_len, 1 + slen);
  end;
  Inc(total_len, Length(f.bssids) * 6);

  SetLength(blob, total_len);
  pos := 0;
  WriteU16LE(blob, pos, FILTER_BLOB_VERSION);
  blob[pos] := byte(Ord(f.rssi_floor));
  Inc(pos);

  WriteU16LE(blob, pos, word(Length(f.ssids)));
  for i := 0 to Length(f.ssids) - 1 do
  begin
    slen := Length(f.ssids[i]);
    blob[pos] := byte(slen);
    Inc(pos);
    for k := 1 to slen do
    begin
      blob[pos] := byte(f.ssids[i][k]);
      Inc(pos);
    end;
  end;

  WriteU16LE(blob, pos, word(Length(f.bssids)));
  for i := 0 to Length(f.bssids) - 1 do
    for k := 0 to 5 do
    begin
      blob[pos] := f.bssids[i][k];
      Inc(pos);
    end;

  Result := (pos = total_len);
end;

function FilterDecodeBlob(const blob: TFilterBlob; out f: TApFilter): boolean;
var
  pos, i, k: integer;
  ver, n_ssid, n_bssid: word;
  rf_ord, slen: byte;
  s: string;
begin
  f := APFilterEmpty;
  pos := 0;

  if not ReadU16LE(blob, pos, ver) then
    exit(False);
  if ver <> FILTER_BLOB_VERSION then
    exit(False);

  if pos + 1 > Length(blob) then
    exit(False);
  rf_ord := blob[pos];
  Inc(pos);
  if rf_ord > Ord(High(TRssiFloor)) then
    exit(False);
  f.rssi_floor := TRssiFloor(rf_ord);

  if not ReadU16LE(blob, pos, n_ssid) then
    exit(False);
  if n_ssid > AP_FILTER_MAX_ITEMS then
    exit(False);

  SetLength(f.ssids, n_ssid);
  for i := 0 to integer(n_ssid) - 1 do
  begin
    if pos + 1 > Length(blob) then
      exit(False);
    slen := blob[pos];
    Inc(pos);
    if (slen > 32) or (pos + integer(slen) > Length(blob)) then
      exit(False);
    SetLength(s, slen);
    for k := 1 to integer(slen) do
    begin
      s[k] := chr(blob[pos]);
      Inc(pos);
    end;
    f.ssids[i] := s;
  end;

  if not ReadU16LE(blob, pos, n_bssid) then
    exit(False);
  if n_bssid > AP_FILTER_MAX_ITEMS then
    exit(False);
  if (n_ssid > 0) and (n_bssid > 0) then
    exit(False);
  if pos + integer(n_bssid) * 6 <> Length(blob) then
    exit(False);

  SetLength(f.bssids, n_bssid);
  for i := 0 to integer(n_bssid) - 1 do
    for k := 0 to 5 do
    begin
      f.bssids[i][k] := blob[pos];
      Inc(pos);
    end;

  Result := True;
end;

procedure EraseFromNvs;
var
  h: Tnvs_handle_t;
  err: esp_err_t;
begin
  err := nvs_open(FILTER_NVS_NS, NVS_READWRITE, @h);
  if err <> ESP_OK then
  begin
    writeln(TAGmsg, ': W nvs_open RW failed: ', err);
    exit;
  end;
  try
    err := nvs_erase_key(h, FILTER_NVS_KEY);
    if (err <> ESP_OK) and (err <> ESP_ERR_NVS_NOT_FOUND) then
      writeln(TAGmsg, ': W nvs_erase_key failed: ', err)
    else if err = ESP_OK then
    begin
      err := nvs_commit(h);
      if err <> ESP_OK then
        writeln(TAGmsg, ': W nvs_commit (erase) failed: ', err);
    end;
  finally
    nvs_close(h);
  end;
end;

procedure FilterStoreLoad;
var
  h: Tnvs_handle_t;
  err: esp_err_t;
  sz: PtrUInt;
  blob: TFilterBlob;
  f: TApFilter;
begin
  err := nvs_open(FILTER_NVS_NS, NVS_READONLY, @h);
  if err = ESP_ERR_NVS_NOT_FOUND then
  begin
    APStoreSetFilter(APFilterEmpty);
    writeln(TAGmsg, ': I no saved filter in NVS (unfiltered)');
    exit;
  end;
  if err <> ESP_OK then
  begin
    APStoreSetFilter(APFilterEmpty);
    writeln(TAGmsg, ': W nvs_open RO failed (', err, '), starting unfiltered');
    exit;
  end;
  try
    sz := 0;
    err := nvs_get_blob(h, FILTER_NVS_KEY, nil, @sz);
    if err = ESP_ERR_NVS_NOT_FOUND then
    begin
      APStoreSetFilter(APFilterEmpty);
      writeln(TAGmsg, ': I no saved filter key (unfiltered)');
      exit;
    end;
    if (err <> ESP_OK) or (sz = 0) or (sz > 4096) then
    begin
      APStoreSetFilter(APFilterEmpty);
      writeln(TAGmsg, ': W invalid saved filter blob (err=', err, ' sz=', sz, '), starting unfiltered');
      exit;
    end;
    SetLength(blob, sz);
    err := nvs_get_blob(h, FILTER_NVS_KEY, @blob[0], @sz);
    if (err <> ESP_OK) or (not FilterDecodeBlob(blob, f)) or (not APStoreSetFilter(f)) then
    begin
      APStoreSetFilter(APFilterEmpty);
      writeln(TAGmsg, ': W corrupt/incompatible filter blob, starting unfiltered');
      exit;
    end;
    writeln(TAGmsg, ': I restored filter (ssids=', Length(f.ssids),
      ' bssids=', Length(f.bssids), ' floor=', Ord(f.rssi_floor), ')');
  finally
    nvs_close(h);
  end;
end;

procedure FilterStoreApply(const f: TApFilter);
var
  cur, actual: TApFilter;
  blob: TFilterBlob;
  h: Tnvs_handle_t;
  err: esp_err_t;
begin
  APStoreGetFilter(cur);
  if not APStoreSetFilter(f) then
  begin
    writeln(TAGmsg, ': W FilterStoreApply rejected invalid filter');
    exit;
  end;
  APStoreGetFilter(actual);
  if APFilterEqual(cur, actual) then
    exit;  { unchanged: skip NVS write }

  if not APFilterIsActive(actual) then
  begin
    EraseFromNvs;
    exit;
  end;

  if not FilterEncodeBlob(actual, blob) then
  begin
    writeln(TAGmsg, ': W FilterEncodeBlob failed');
    exit;
  end;

  err := nvs_open(FILTER_NVS_NS, NVS_READWRITE, @h);
  if err <> ESP_OK then
  begin
    writeln(TAGmsg, ': W nvs_open RW failed: ', err);
    exit;
  end;
  try
    err := nvs_set_blob(h, FILTER_NVS_KEY, @blob[0], Length(blob));
    if err <> ESP_OK then
      writeln(TAGmsg, ': W nvs_set_blob failed: ', err)
    else
    begin
      err := nvs_commit(h);
      if err <> ESP_OK then
        writeln(TAGmsg, ': W nvs_commit failed: ', err);
    end;
  finally
    nvs_close(h);
  end;
end;

procedure FilterStoreClear;
var
  cur: TApFilter;
begin
  APStoreGetFilter(cur);
  APStoreSetFilter(APFilterEmpty);
  EraseFromNvs;
  if APFilterIsActive(cur) then
    writeln(TAGmsg, ': I filter cleared');
end;

end.
