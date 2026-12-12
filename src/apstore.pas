{ apstore - AP registry shared between the WiFi scanner task and the UI,
  same shape as the C wifi_analyzer's ap_store (main/ap_store.c):
  one entry per BSSID with a ring of RSSI samples (one per scan cycle),
  a stable palette slot for chart coloring, a monotonic revision counter
  the UI repaint gate reads, and a strongest-first sorted snapshot copy.

  DELIBERATE DEVIATIONS from the C store:
  - an entry that misses two consecutive scans is evicted
    (APStoreSweepMisses, called by the scanner at every cycle end) -
    freshness over history; the C original keeps stale entries until
    the LRU replace;
  - colors are an EXCLUSIVE pool of AP_PALETTE_SLOTS slots + one shared
    fallback (AP_COLOR_NONE): an uncolored AP whose latest RSSI ranks
    in the top 3 claims the lowest free slot for its lifetime
    (APStoreAssignColors, same cycle-end hook); eviction returns the
    slot to the pool. The C original hands out round-robin colors to
    every newcomer and shares them once slots run out.

  Task safety: one mutex (esp_semphr) protects the shared entries.
  Pascal threads must be initialized before this unit is used by tasks. }

unit apstore;

{$mode objfpc}{$H+}

interface

uses
  esp_semphr;  { mutex primitives (esp-units freertos-fpc, L1) }

const
  AP_STORE_MAX_APS = 64;
  AP_HIST_LEN = 96;
  AP_PALETTE_SLOTS = 8;
  { not a pool slot: render with the shared fallback color }
  AP_COLOR_NONE = AP_PALETTE_SLOTS;

  { RSSI sentinel: never produced by esp_wifi (real RSSI >= -128) }
  AP_RSSI_NONE = -128;

  { Hard upper bound for persisted/active filter key lists (F3) }
  AP_FILTER_MAX_ITEMS = 64;

type
  TBssid = array[0..5] of byte;

  TRssiFloor = (rfOff, rf50, rf60, rf70);

  TApFilter = record
    ssids: array of string;
    bssids: array of TBssid;
    rssi_floor: TRssiFloor;
  end;

  TAPEntry = record
    bssid: TBssid;
    ssid: string;
    channel: integer;
    second_chan: byte;   { wifi_second_chan_t: 0=none, 1=above, 2=below }
    width_mhz: byte;     { 20, 40, 80, 160 }
    rssi_hist: array[0..AP_HIST_LEN - 1] of shortint;  { ring: oldest at head }
    hist_head: byte;
    hist_count: byte;
    last_seen_ms: longword;
    color_idx: byte;
    miss_count: byte;   { consecutive scans that did not see this BSSID }
  end;
  TAPEntries = array of TAPEntry;

{ Filter value helpers (deep copy, equality, emptiness, dBm threshold) }
function APFilterEmpty: TApFilter;
function APFilterIsActive(const f: TApFilter): boolean;
procedure APFilterCopy(const src: TApFilter; out dst: TApFilter);
function APFilterEqual(const a, b: TApFilter): boolean;
function APRssiFloorDbm(rf: TRssiFloor): integer;
function APBssidEqual(const a, b: TBssid): boolean;

{ create the mutex; call once before any task touches the store }
procedure APStoreInit;

{ clear all AP entries and history samples, bumping revision; filter intact }
procedure APStoreClear;

{ record one scan result (fields read from a C wifi_ap_record_t blob by
  the caller, which owns the offsets); now_ms from esp_timer }
procedure APStoreAdd(const bssid: TBssid;
  const ssid: string; channel, second_chan, width_mhz: integer;
  rssi: shortint; now_ms: longword);

function APStoreCount: integer;

{ monotonic data revision: bumps on every store or filter change }
function APStoreRevision: longword;

{ read-side filter state (called via filterstore.pas; deep-copied under mutex).
  Returns False if invariant is violated (both ssids and bssids non-empty, or
  either list exceeds AP_FILTER_MAX_ITEMS). }
function APStoreSetFilter(const f: TApFilter): boolean;
procedure APStoreGetFilter(out f: TApFilter);

{ copy filtered view entries, sorted by latest RSSI (strongest first), and
  return total APStore entry count atomically under the same mutex (F1) }
function APStoreCopySorted(out out_entries: TAPEntries;
  out total_count: integer): integer;

{ copy ALL APStore entries (ignoring filter), sorted strongest-first;
  used strictly to build pull-down menu candidate lists }
function APStoreCopyAll(out out_entries: TAPEntries): integer;

{ end-of-scan bookkeeping: entries seen by the scan that started at
  scan_started_ms reset their miss count; the rest increment it; two
  consecutive misses evict (see the header note). Runs every cycle,
  empty or failed scans included. }
procedure APStoreSweepMisses(const scan_started_ms: longword);

{ end-of-scan color promotion: walk the RSSI-sorted top 3 within the current
  filtered view; uncolored entries claim the lowest free palette slot for
  their lifetime. Hidden colored entries retain their slots until evicted. }
procedure APStoreAssignColors;

{ newest sample of an entry (its sort key) }
function APLatestRssi(const e: TAPEntry): shortint;

implementation

var
  entries: array[0..AP_STORE_MAX_APS - 1] of TAPEntry;
  entry_count: integer = 0;
  color_used: array[0..AP_PALETTE_SLOTS - 1] of boolean;
  cur_filter: TApFilter;
  revision: longword = 0;
  mutex: pointer;

function APBssidEqual(const a, b: TBssid): boolean;
begin
  Result := (a[0] = b[0]) and (a[1] = b[1]) and (a[2] = b[2]) and
            (a[3] = b[3]) and (a[4] = b[4]) and (a[5] = b[5]);
end;

function APFilterEmpty: TApFilter;
begin
  Result.ssids := nil;
  Result.bssids := nil;
  Result.rssi_floor := rfOff;
end;

function APFilterIsActive(const f: TApFilter): boolean;
begin
  Result := (Length(f.ssids) > 0) or (Length(f.bssids) > 0) or
            (f.rssi_floor <> rfOff);
end;

function APRssiFloorDbm(rf: TRssiFloor): integer;
begin
  case rf of
    rf50: Result := -50;
    rf60: Result := -60;
    rf70: Result := -70;
  else
    Result := AP_RSSI_NONE;
  end;
end;

procedure APFilterCopy(const src: TApFilter; out dst: TApFilter);
var
  i: integer;
begin
  dst.rssi_floor := src.rssi_floor;
  SetLength(dst.ssids, Length(src.ssids));
  for i := 0 to Length(src.ssids) - 1 do
  begin
    dst.ssids[i] := Copy(src.ssids[i], 1, Length(src.ssids[i]));
    UniqueString(dst.ssids[i]);
  end;
  SetLength(dst.bssids, Length(src.bssids));
  for i := 0 to Length(src.bssids) - 1 do
    dst.bssids[i] := src.bssids[i];
end;

function APFilterEqual(const a, b: TApFilter): boolean;
var
  i, j: integer;
  found: boolean;
begin
  if (a.rssi_floor <> b.rssi_floor) or
     (Length(a.ssids) <> Length(b.ssids)) or
     (Length(a.bssids) <> Length(b.bssids)) then
    exit(False);
  for i := 0 to Length(a.ssids) - 1 do
  begin
    found := False;
    for j := 0 to Length(b.ssids) - 1 do
      if a.ssids[i] = b.ssids[j] then
      begin
        found := True;
        break;
      end;
    if not found then
      exit(False);
  end;
  for i := 0 to Length(a.bssids) - 1 do
  begin
    found := False;
    for j := 0 to Length(b.bssids) - 1 do
      if APBssidEqual(a.bssids[i], b.bssids[j]) then
      begin
        found := True;
        break;
      end;
    if not found then
      exit(False);
  end;
  Result := True;
end;

{ Caller holds mutex (or works on a local copy). }
function EntryMatchesFilter(const e: TAPEntry; const f: TApFilter): boolean;
var
  i: integer;
  matched: boolean;
begin
  if (f.rssi_floor <> rfOff) and (APLatestRssi(e) < APRssiFloorDbm(f.rssi_floor)) then
    exit(False);

  if Length(f.ssids) > 0 then
  begin
    matched := False;
    for i := 0 to Length(f.ssids) - 1 do
      if e.ssid = f.ssids[i] then
      begin
        matched := True;
        break;
      end;
    if not matched then
      exit(False);
  end
  else if Length(f.bssids) > 0 then
  begin
    matched := False;
    for i := 0 to Length(f.bssids) - 1 do
      if APBssidEqual(e.bssid, f.bssids[i]) then
      begin
        matched := True;
        break;
      end;
    if not matched then
      exit(False);
  end;

  Result := True;
end;

{ Deduplicate and validate incoming filter into norm; returns False on violation. }
function NormalizeFilter(const src: TApFilter; out norm: TApFilter): boolean;
var
  i, j: integer;
  dup: boolean;
begin
  norm := APFilterEmpty;
  if (Length(src.ssids) > 0) and (Length(src.bssids) > 0) then
    exit(False);
  if (Length(src.ssids) > AP_FILTER_MAX_ITEMS) or
     (Length(src.bssids) > AP_FILTER_MAX_ITEMS) then
    exit(False);

  norm.rssi_floor := src.rssi_floor;

  for i := 0 to Length(src.ssids) - 1 do
  begin
    if Length(src.ssids[i]) > 32 then
      exit(False);
    dup := False;
    for j := 0 to Length(norm.ssids) - 1 do
      if norm.ssids[j] = src.ssids[i] then
      begin
        dup := True;
        break;
      end;
    if not dup then
    begin
      SetLength(norm.ssids, Length(norm.ssids) + 1);
      norm.ssids[High(norm.ssids)] := Copy(src.ssids[i], 1, Length(src.ssids[i]));
      UniqueString(norm.ssids[High(norm.ssids)]);
    end;
  end;

  for i := 0 to Length(src.bssids) - 1 do
  begin
    dup := False;
    for j := 0 to Length(norm.bssids) - 1 do
      if APBssidEqual(norm.bssids[j], src.bssids[i]) then
      begin
        dup := True;
        break;
      end;
    if not dup then
    begin
      SetLength(norm.bssids, Length(norm.bssids) + 1);
      norm.bssids[High(norm.bssids)] := src.bssids[i];
    end;
  end;

  Result := True;
end;

procedure SortEntriesStrongest(var arr: TAPEntries; n: integer);
var
  i, j: integer;
  tmp: TAPEntry;
begin
  for i := 1 to n - 1 do
  begin
    tmp := arr[i];
    j := i - 1;
    while (j >= 0) and (APLatestRssi(arr[j]) < APLatestRssi(tmp)) do
    begin
      arr[j + 1] := arr[j];
      Dec(j);
    end;
    arr[j + 1] := tmp;
  end;
end;

{ Caller holds the store mutex. }
procedure RebuildColorUsage;
var
  i: integer;
begin
  FillChar(color_used, SizeOf(color_used), 0);
  for i := 0 to entry_count - 1 do
    if entries[i].color_idx < AP_PALETTE_SLOTS then
      color_used[entries[i].color_idx] := True;
end;

procedure APStoreInit;
begin
  mutex := xSemaphoreCreateMutex;
  if mutex = nil then
    RunError(203);
  entry_count := 0;
  FillChar(color_used, SizeOf(color_used), 0);
  cur_filter := APFilterEmpty;
  revision := 0;
end;

procedure APStoreClear;
var
  i: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    for i := 0 to entry_count - 1 do
      entries[i] := Default(TAPEntry);
    entry_count := 0;
    RebuildColorUsage;
    Inc(revision);
  finally
    xSemaphoreGive(mutex);
  end;
end;

procedure APStoreAdd(const bssid: TBssid;
  const ssid: string; channel, second_chan, width_mhz: integer;
  rssi: shortint; now_ms: longword);
var
  i, idx, oldest: integer;
  e: ^TAPEntry;
  slot: byte;
  replaced: boolean;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);  { portMAX_DELAY }
  try
    replaced := False;
    idx := -1;
    for i := 0 to entry_count - 1 do
      if (entries[i].bssid[0] = bssid[0]) and (entries[i].bssid[1] = bssid[1])
         and (entries[i].bssid[2] = bssid[2]) and (entries[i].bssid[3] = bssid[3])
         and (entries[i].bssid[4] = bssid[4]) and (entries[i].bssid[5] = bssid[5]) then
      begin
        idx := i;
        break;
      end;

    if idx < 0 then
    begin
      if entry_count < AP_STORE_MAX_APS then
        idx := entry_count
      else
      begin
        { full: replace the least-recently-seen entry (C ap_store.c:69) }
        oldest := 0;
        for i := 1 to AP_STORE_MAX_APS - 1 do
          if entries[i].last_seen_ms < entries[oldest].last_seen_ms then
            oldest := i;
        idx := oldest;
        replaced := True;
      end;
      entries[idx] := Default(TAPEntry);
      entries[idx].bssid[0] := bssid[0];
      entries[idx].bssid[1] := bssid[1];
      entries[idx].bssid[2] := bssid[2];
      entries[idx].bssid[3] := bssid[3];
      entries[idx].bssid[4] := bssid[4];
      entries[idx].bssid[5] := bssid[5];
      entries[idx].color_idx := AP_COLOR_NONE;   { colors are granted by
                                    APStoreAssignColors, not at add time }
      if idx = entry_count then
        Inc(entry_count);
      if replaced then
        RebuildColorUsage;
    end;

    e := @entries[idx];
    e^.ssid := ssid;
    e^.channel := channel;
    if (second_chan >= 0) and (second_chan <= 2) then
      e^.second_chan := byte(second_chan)
    else
      e^.second_chan := 0;
    if (width_mhz >= 20) and (width_mhz <= 160) then
      e^.width_mhz := byte(width_mhz)
    else
      e^.width_mhz := 20;
    e^.last_seen_ms := now_ms;
    slot := (e^.hist_head + e^.hist_count) mod AP_HIST_LEN;
    e^.rssi_hist[slot] := rssi;
    if e^.hist_count < AP_HIST_LEN then
      Inc(e^.hist_count)
    else
      e^.hist_head := (e^.hist_head + 1) mod AP_HIST_LEN;
    Inc(revision);
  finally
    xSemaphoreGive(mutex);
  end;
end;

function APStoreCount: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    Result := entry_count;
  finally
    xSemaphoreGive(mutex);
  end;
end;

function APStoreRevision: longword;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    Result := revision;
  finally
    xSemaphoreGive(mutex);
  end;
end;

function APLatestRssi(const e: TAPEntry): shortint;
begin
  if e.hist_count = 0 then
    exit(AP_RSSI_NONE);
  Result := e.rssi_hist[(e.hist_head + e.hist_count - 1) mod AP_HIST_LEN];
end;

procedure APStoreSweepMisses(const scan_started_ms: longword);
var
  i: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    i := 0;
    while i < entry_count do
    begin
      if entries[i].last_seen_ms >= scan_started_ms then
        entries[i].miss_count := 0
      else
        Inc(entries[i].miss_count);
      if entries[i].miss_count >= 2 then
      begin
        { swap-remove: iteration order is irrelevant (reads sort a copy) }
        if i < entry_count - 1 then
          entries[i] := entries[entry_count - 1];
        Dec(entry_count);
        RebuildColorUsage;
        Inc(revision);
        { do not Inc(i): the swapped-in entry is not examined yet }
      end
      else
        Inc(i);
    end;
  finally
    xSemaphoreGive(mutex);
  end;
end;

function APStoreSetFilter(const f: TApFilter): boolean;
var
  norm: TApFilter;
begin
  if not NormalizeFilter(f, norm) then
    exit(False);
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    if not APFilterEqual(cur_filter, norm) then
    begin
      APFilterCopy(norm, cur_filter);
      Inc(revision);
    end;
    Result := True;
  finally
    xSemaphoreGive(mutex);
  end;
end;

procedure APStoreGetFilter(out f: TApFilter);
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    APFilterCopy(cur_filter, f);
  finally
    xSemaphoreGive(mutex);
  end;
end;

procedure APStoreAssignColors;
var
  order: array[0..AP_STORE_MAX_APS - 1] of integer;
  i, j, n, t, k, slot: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    n := 0;
    for i := 0 to entry_count - 1 do
      if EntryMatchesFilter(entries[i], cur_filter) then
      begin
        order[n] := i;
        Inc(n);
      end;
    { insertion sort view entries by latest RSSI, strongest first }
    for i := 1 to n - 1 do
    begin
      t := order[i];
      j := i - 1;
      while (j >= 0) and (APLatestRssi(entries[order[j]]) < APLatestRssi(entries[t])) do
      begin
        order[j + 1] := order[j];
        Dec(j);
      end;
      order[j + 1] := t;
    end;
    for i := 0 to 2 do
    begin
      if i >= n then
        break;
      if APLatestRssi(entries[order[i]]) < -80 then
        break;
      if entries[order[i]].color_idx = AP_COLOR_NONE then
      begin
        slot := -1;
        for k := 0 to AP_PALETTE_SLOTS - 1 do
          if not color_used[k] then
          begin
            slot := k;
            break;
          end;
        if slot < 0 then
          break;   { pool empty: no promotions this cycle }
        color_used[slot] := True;
        entries[order[i]].color_idx := slot;
        Inc(revision);
      end;
    end;
  finally
    xSemaphoreGive(mutex);
  end;
end;

function APStoreCopySorted(out out_entries: TAPEntries;
  out total_count: integer): integer;
var
  i, n: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    total_count := entry_count;
    SetLength(out_entries, entry_count);
    n := 0;
    for i := 0 to entry_count - 1 do
      if EntryMatchesFilter(entries[i], cur_filter) then
      begin
        out_entries[n] := entries[i];
        Inc(n);
      end;
  finally
    xSemaphoreGive(mutex);
  end;
  SetLength(out_entries, n);
  SortEntriesStrongest(out_entries, n);
  Result := n;
end;

function APStoreCopyAll(out out_entries: TAPEntries): integer;
var
  i, n: integer;
begin
  xSemaphoreTake(mutex, $FFFFFFFF);
  try
    n := entry_count;
    SetLength(out_entries, n);
    for i := 0 to n - 1 do
      out_entries[i] := entries[i];
  finally
    xSemaphoreGive(mutex);
  end;
  SortEntriesStrongest(out_entries, n);
  Result := n;
end;

end.
