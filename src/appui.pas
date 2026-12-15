{ appui - LVGL chrome: status bar, view toggles, raster chart canvas.
  15 ms tick: full redraw on UtilNeedFullPaint / revision change; during
  a util sweep, patch one channel column per dwell.

  Rounded corners (requirement 7): status bar is dark-on-dark; chart
  margins keep axes/labels off the AMOLED cutouts.

  Views: CH (channel util + AP curves) and HIST (strongest RSSI%). }

unit appui;

{$mode objfpc}{$H+}

interface

uses
  c_bmgr,           { esp_err_t }
  c_lvgl,           { LVGL 9.6 working subset (esp-units submodule) }
  boardlvgl,
  SysUtils,         { IntToStr }
  c_wifi,           { esp_timer_get_time }
  boardbattery,     { the board's battery monitor (BMGR facade) }
  uiflex,           { pure Pascal LVGL flex layout helpers }
  filterstore,      { sole entry point for persisting/clearing TApFilter }
  chartdraw, chartplot, chartsmodel, apstore, scanner;

const
  SCREEN_W = 480;
  SCREEN_H = 480;

  { status bar: dark strip, info inset >=24 px from the screen edges }
  BAR_X = 4;
  BAR_Y = 4;
  BAR_W = SCREEN_W - 8;   { 472 }
  BAR_H = 36;

  { chart canvas: (0,40)-(480,480), ARGB8888 (touches bottom of status bar) }
  CANVAS_X = 0;
  CANVAS_Y = 40;
  CANVAS_W = SCREEN_W;
  CANVAS_H = SCREEN_H - CANVAS_Y;

  { app.py/C-app chrome colors }
  SCREEN_BG    = $14161A;
  BAR_BG       = $1B1E24;
  TAB_ACTIVE   = $2D6CDF;
  TAB_IDLE     = $262A31;
  SCAN_ON      = $4CAF50;
  SCAN_OFF     = $555B60;
  TEXT_WHITE   = $FFFFFF;
  TEXT_DIM     = $9AA0A6;

  { battery widget: cell-phone style shell + level bar in the status bar }
  BAT_CHARGE_GREEN = $34C759;  { iOS charging green }
  BAT_GREEN        = $4ADE80;  { healthy }
  BAT_AMBER        = $FBBF24;  { low }
  BAT_RED          = $F87171;  { critical }
  BAT_TEXT         = $E5E9F0;
  BAT_SHELL_BG     = $14161A;
  BAT_SHELL_BORDER = $D0D7DE;
  { battery current above this (mA) reads as charging }
  BAT_CHARGE_MIN_MA = 3;
  { LV_SYMBOL_* UTF-8 bytes verified in lv_font_montserrat_14.c }
  LV_SYMBOL_CHARGE: PChar = #$EF#$83#$A7;
  LV_SYMBOL_OK:     PChar = #$EF#$80#$8C;
  LV_SYMBOL_CLOSE:  PChar = #$EF#$80#$8D;
  LV_SYMBOL_BULLET: PChar = #$E2#$80#$A2;
  FILTER_ACCENT           = $60A5FA;

  { montserrat_14: label top = cairo baseline - (16 - 3) }
  LABEL_BASELINE_OFFSET = 13;

  { label pool: channel view 7 dBm + 25 ch + 10 SSID = 42, history 13 }
  N_LABELS = 48;

  { Mosaico (ESP32-S31) is 2.4 GHz only; keep 5 GHz demo code intact for
    future dual-band ports, but hide the 5G entry on Mosaico. }
  ENABLE_5G_VIEW = False;

  { view registry: 0 = CH, 1 = HIST }
  VIEW_COUNT = 2;
  VIEW_NAMES: array[0..VIEW_COUNT - 1] of PChar = ('CH', 'HIST');

  { canvas gesture codes (matched with wa_gesture_obj_cb in wifi_cfg_shim.c) }
  WA_GESTURE_NONE        = 0;
  WA_GESTURE_SWIPE_LEFT  = 1;
  WA_GESTURE_SWIPE_RIGHT = 2;
  WA_GESTURE_SWIPE_UP    = 3;
  WA_GESTURE_SWIPE_DOWN  = 4;
  WA_GESTURE_DRAG_BEGIN  = 5;
  WA_GESTURE_DRAG_MOVE   = 6;
  WA_GESTURE_DRAG_END    = 7;
  WA_GESTURE_DOUBLE_TAP  = 8;

var
  { the chart canvas pixel buffer; the program allocates it (GetMem,
    PSRAM) before UIStart }
  canvas_buf: pointer;

{ bring the chrome up (call once under TBoardLvgl.UILock, after Start) }
procedure UIStart;

implementation

type
  TlvTimerCb = procedure(timer: pointer); cdecl;
  TWaGestureCb = procedure(gtype, x, y, dx, dy: cint32); cdecl;
  TlvArea = record
    x1, y1, x2, y2: cint32;
  end;

  { Candidate list UI types (DESIGN.md 4.4; UI-internal, frozen while shade open) }
  TFilterMode = (fmSsid, fmBssid);

  TSSIDCandidate = record
    ssid: string;
    ap_count: integer;
    strongest_rssi: shortint;
    present: boolean;
    checked: boolean;
  end;

  TBssidCandidate = record
    bssid: TBssid;
    ssid: string;
    rssi: shortint;
    present: boolean;
    checked: boolean;
  end;

{ app-side LVGL growth (the submodule is frozen; these land back in
  esp-units' c_lvgl when it next evolves) }
function lv_timer_create(cb: TlvTimerCb; period_ms: cuint;
  user_data: pointer): pointer; cdecl; external;
function lv_event_get_user_data(e: plv_event_t): pointer; cdecl; external;
function lv_obj_get_child(obj: plv_obj_t; idx: cint32): plv_obj_t; cdecl; external;
function lv_obj_invalidate_area(obj: plv_obj_t; const area: TlvArea): cint; cdecl; external;
procedure lv_obj_scroll_to_y(obj: plv_obj_t; y: cint32; anim_en: cint); cdecl; external;
function wa_touch_indicator_start(indev: pointer): cbool; cdecl; external;
procedure wa_gesture_attach(target: plv_obj_t; cb: TWaGestureCb); cdecl; external;
procedure wa_gesture_set_state(active_view, panel_open: cint32); cdecl; external;
procedure wa_gesture_set_shade(scroll_obj: plv_obj_t; handle_y_min: cint32); cdecl; external;
function wa_free_internal_sram: longword; cdecl; external;

const
  SHADE_BG         = $161920;
  SHADE_HDR_BG     = $1B1E24;
  SHADE_CARD_ON    = $1E3A5F;
  SHADE_CARD_OFF   = $1D2028;
  SHADE_ROW_ON     = $1D3557;
  SHADE_ROW_OFF    = $1E222A;
  SHADE_DIVIDER    = $2D333B;
  SHADE_ACTION_BG  = $374151;
  SHADE_RESET_BG   = $7F1D1D;
  SHADE_HANDLE_Y   = 440;

var
  canvas_obj: plv_obj_t;
  empty_lbl: plv_obj_t;
  bar: plv_obj_t;
  bar_left_lbl: plv_obj_t;
  bar_view_lbl: plv_obj_t;
  dot: plv_obj_t;
  ap_label: plv_obj_t;
  { Full-screen Android pull-down shade widgets }
  quick_panel: plv_obj_t;
  shade_scroll: plv_obj_t;
  shade_list: plv_obj_t;
  shade_flt_lbl: plv_obj_t;
  shade_dot: plv_obj_t;
  shade_ap_lbl: plv_obj_t;
  shade_bat_lbl: plv_obj_t;
  shade_view_lbl: plv_obj_t;
  quick_span_btns: array[0..2] of plv_obj_t;
  shade_view_btns: array[0..VIEW_COUNT - 1] of plv_obj_t;
  floor_btns: array[TRssiFloor] of plv_obj_t;
  card_ssid, card_bssid: plv_obj_t;
  card_ssid_sub, card_bssid_sub: plv_obj_t;
  cand_row_objs: array of plv_obj_t;
  cand_left_lbls: array of plv_obj_t;
  { Draft filter state while shade is open }
  draft_mode: TFilterMode = fmSsid;
  draft_floor: TRssiFloor = rfOff;
  ssid_cands: array of TSSIDCandidate;
  bssid_cands: array of TBssidCandidate;
  label_pool: array[0..N_LABELS - 1] of plv_obj_t;
  active_view: integer = 0;
  active_span_mode: integer = 0;
  quick_panel_open: boolean = false;
  drag_start_v0: Single = CH_MIN;
  drag_start_v1: Single = CH_MAX;
  last_drawn_v0: Single = CH_MIN;
  repaint_pending: byte = 0;
  drawn_revision: longword = 0;
  drawn_util_rev: longword = 0;
  last_vis_count: longint = -1;
  last_tot_count: longint = -1;
  last_filter_text: string = '';
  last_scan_busy: shortint = -1;
  last_bat_poll_us: int64 = 0;
  { battery widget objects; the last values drawn (-2 = nothing yet, so
    the first update always paints) }
  bat_pct_lbl: plv_obj_t;
  bat_body: plv_obj_t;
  bat_fill: plv_obj_t;
  last_bat_soc: integer = -2;
  last_bat_chg: integer = -2;
  last_bat_txt: string = '--%';
  snap: TAPEntries;
  snap_total: integer = 0;
  nets: TNetArray;
  fake_5g_nets: TNetArray;

function Plot: TPlot; inline;
begin
  Result.Buf := canvas_buf;
  Result.W := CANVAS_W;
  Result.H := CANVAS_H;
end;

procedure SyncLabels(const labels: TChartLabels);
var
  i: integer;
begin
  for i := 0 to N_LABELS - 1 do
  begin
    if i < Length(labels) then
    begin
      lv_label_set_text(label_pool[i], PChar(labels[i].text));
      { canvas coordinates -> screen: canvas sits at (CANVAS_X, CANVAS_Y);
        labels are canvas children, so positions stay canvas-local }
      lv_obj_set_pos(label_pool[i], labels[i].x,
        labels[i].y - LABEL_BASELINE_OFFSET);
      lv_obj_set_style_text_color(label_pool[i],
        ColorMake((labels[i].rgb shr 16) and $FF,
                  (labels[i].rgb shr 8) and $FF,
                  labels[i].rgb and $FF), LV_STYLE_MAIN);
      lv_obj_remove_flag(label_pool[i], LV_OBJ_FLAG_HIDDEN);
    end
    else
      lv_obj_add_flag(label_pool[i], LV_OBJ_FLAG_HIDDEN);
  end;
end;

function FilterSummaryText(const f: TApFilter): string;
var
  floor_str: string;
begin
  Result := '';
  if Length(f.ssids) > 0 then
    Result := 'SSID'
  else if Length(f.bssids) > 0 then
    Result := 'MAC';

  case f.rssi_floor of
    rf50: floor_str := '>=-50';
    rf60: floor_str := '>=-60';
    rf70: floor_str := '>=-70';
  else
    floor_str := '';
  end;

  if floor_str <> '' then
  begin
    if Result <> '' then
      Result := Result + ' ' + floor_str
    else
      Result := floor_str;
  end;
end;

procedure UpdateStatusBarText;
var
  f: TApFilter;
  flt_active: boolean;
  left_txt, ap_txt: string;
  vis_n, tot_n: longint;
begin
  APStoreGetFilter(f);
  flt_active := APFilterIsActive(f);

  if flt_active then
    left_txt := FilterSummaryText(f)
  else
    left_txt := 'WiFi Analyzer';

  if left_txt <> last_filter_text then
  begin
    last_filter_text := left_txt;
    lv_label_set_text(bar_left_lbl, PChar(left_txt));
    if flt_active then
      lv_obj_set_style_text_color(bar_left_lbl,
        ColorMake((FILTER_ACCENT shr 16) and $FF,
          (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN)
    else
      lv_obj_set_style_text_color(bar_left_lbl,
        ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  end;

  if chartsmodel.ChBand5G then
  begin
    vis_n := Length(fake_5g_nets);
    tot_n := -1;
    ap_txt := 'AP: ' + IntToStr(vis_n);
  end
  else if flt_active then
  begin
    vis_n := Length(snap);
    tot_n := snap_total;
    ap_txt := 'AP: ' + IntToStr(vis_n) + '/' + IntToStr(tot_n);
  end
  else
  begin
    vis_n := snap_total;
    tot_n := snap_total;
    ap_txt := 'AP: ' + IntToStr(tot_n);
  end;

  if (vis_n <> last_vis_count) or (tot_n <> last_tot_count) then
  begin
    last_vis_count := vis_n;
    last_tot_count := tot_n;
    lv_label_set_text(ap_label, PChar(ap_txt));
  end;

  { Sync shade top status header (pure display; no buttons) }
  if shade_flt_lbl <> nil then
  begin
    lv_label_set_text(shade_flt_lbl, PChar(left_txt));
    if flt_active then
      lv_obj_set_style_text_color(shade_flt_lbl,
        ColorMake((FILTER_ACCENT shr 16) and $FF,
          (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN)
    else
      lv_obj_set_style_text_color(shade_flt_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  end;
  if shade_ap_lbl <> nil then
    lv_label_set_text(shade_ap_lbl, PChar(ap_txt));
  if shade_view_lbl <> nil then
    lv_label_set_text(shade_view_lbl, VIEW_NAMES[active_view]);
end;

procedure RefreshSnapshot;
var
  i, n, rssi: integer;
begin
  APStoreCopySorted(snap, snap_total);
  SetLength(nets, Length(snap));
  n := 0;
  for i := 0 to Length(snap) - 1 do
  begin
    rssi := APLatestRssi(snap[i]);
    if rssi < chartsmodel.DBM_MIN then
      continue;
    nets[n].ssid := snap[i].ssid;
    nets[n].channel := snap[i].channel;
    nets[n].second_chan := snap[i].second_chan;
    nets[n].width_mhz := snap[i].width_mhz;
    nets[n].dbm := rssi;
    if snap[i].color_idx <= High(chartsmodel.PALETTE) then
      nets[n].color := chartsmodel.PALETTE[snap[i].color_idx]
    else
      nets[n].color := chartsmodel.PALETTE_OTHER;
    Inc(n);
  end;
  SetLength(nets, n);
end;

{ Colored APs' rings as history lines in dBm (-80..-20, aligned with CH view);
  uncolored (gray) APs and APs weaker than -80 dBm are excluded. }
procedure BuildHistLines(out lines: THistLines);
var
  i, k, n, dbm: integer;
begin
  SetLength(lines, 0);
  for i := 0 to Length(snap) - 1 do
  begin
    if Length(lines) >= 6 then
      break;
    if snap[i].color_idx > High(chartsmodel.PALETTE) then
      continue;
    if APLatestRssi(snap[i]) < chartsmodel.DBM_MIN then
      continue;
    if snap[i].hist_count < 2 then
      continue;
    SetLength(lines, Length(lines) + 1);
    lines[High(lines)].color := chartsmodel.PALETTE[snap[i].color_idx];
    if snap[i].ssid <> '' then
      lines[High(lines)].name := Copy(snap[i].ssid, 1, 8)
    else
      lines[High(lines)].name := '(hidden)';
    n := snap[i].hist_count;
    SetLength(lines[High(lines)].pts, n);
    for k := 0 to n - 1 do
    begin
      dbm := snap[i].rssi_hist[(snap[i].hist_head + k) mod AP_HIST_LEN];
      if dbm < chartsmodel.DBM_MIN then
        dbm := chartsmodel.DBM_MIN;
      if dbm > chartsmodel.DBM_MAX then
        dbm := chartsmodel.DBM_MAX;
      lines[High(lines)].pts[k] := dbm;
    end;
  end;
end;

procedure RepaintActive;
var
  labels: TChartLabels;
  hlines: THistLines;
  util: TUtil13;
  ch: integer;
  f: TApFilter;
  show_empty: boolean;
begin
  for ch := 0 to 12 do
    util[ch] := scanner.ChannelUtilPM(ch + 1);
  case active_view of
    0:
    begin
      if chartsmodel.ChBand5G then
      begin
        if Length(fake_5g_nets) = 0 then
          BuildFake5GNets(fake_5g_nets);
        DrawChannelView(Plot, fake_5g_nets, 0, util, labels);
      end
      else
      begin
        DrawChannelView(Plot, nets, 0, util, labels);
      end;
    end;
    1:
    begin
      if chartsmodel.ChBand5G then
      begin
        if Length(fake_5g_nets) = 0 then
          BuildFake5GNets(fake_5g_nets);
        BuildFake5GHistLines(hlines);
      end
      else
        BuildHistLines(hlines);
      DrawHistoryView(Plot, hlines, labels);
    end;
  end;
  SyncLabels(labels);
  APStoreGetFilter(f);
  show_empty := (not chartsmodel.ChBand5G) and APFilterIsActive(f) and (Length(snap) = 0);
  if empty_lbl <> nil then
  begin
    if show_empty then
      lv_obj_remove_flag(empty_lbl, LV_OBJ_FLAG_HIDDEN)
    else
      lv_obj_add_flag(empty_lbl, LV_OBJ_FLAG_HIDDEN);
  end;
  UpdateStatusBarText;
  lv_obj_invalidate(canvas_obj);
end;

procedure InvalidateChannelStrip(ch: integer);
var
  plot_w, plot_h, x0, x1: integer;
  ax: TAxisMap;
  area: TlvArea;
begin
  if (ch < CH_MIN) or (ch > CH_MAX) then
    exit;
  plot_w := CANVAS_W - CH_ML - CH_MR;
  plot_h := CANVAS_H - CH_MT - CH_MB;
  ax := ChAxis(plot_w);
  x0 := PlotRound(AxPix(ax, ch - 0.5));
  x1 := PlotRound(AxPix(ax, ch + 0.5));
  if x0 < 0 then
    x0 := 0;
  if x1 >= CANVAS_W then
    x1 := CANVAS_W - 1;
  if x1 < x0 then
    exit;
  area.x1 := (CANVAS_X + x0) and (not 1);
  area.y1 := (CANVAS_Y + CH_MT) and (not 1);
  area.x2 := (CANVAS_X + x1) or 1;
  area.y2 := (CANVAS_Y + CH_MT + plot_h + 1) or 1;
  lv_obj_invalidate_area(canvas_obj, area);
end;

{ ---- battery widget: the readings come from the board's monitor
  (TBoardBattery), polled by the tick; LVGL is touched only when the
  drawn state changes ---- }

procedure BatteryWidgetUpdate;
var
  soc, current_ma, voltage_mv, chg, fill_w: integer;
  fill_hex, text_hex: LongWord;
  txt: string;
begin
  if TBoardBattery.Read(soc, current_ma, voltage_mv) <> ESP_OK then
  begin
    soc := -1;
    chg := 0;
  end
  else
    chg := Ord(current_ma > BAT_CHARGE_MIN_MA);
  if (soc = last_bat_soc) and (chg = last_bat_chg) then
    exit;
  last_bat_soc := soc;
  last_bat_chg := chg;

  if soc < 0 then
  begin
    lv_label_set_text(bat_pct_lbl, '--%');
    lv_obj_set_style_text_color(bat_pct_lbl,
      ColorMake((TEXT_DIM shr 16) and $FF, (TEXT_DIM shr 8) and $FF,
        TEXT_DIM and $FF), LV_STYLE_MAIN);
    lv_obj_set_size(bat_fill, 0, 8);
    exit;
  end;

  if chg <> 0 then
    txt := IntToStr(soc) + '% ' + LV_SYMBOL_CHARGE
  else
    txt := IntToStr(soc) + '%';
  last_bat_txt := txt;
  lv_label_set_text(bat_pct_lbl, PChar(txt));
  if shade_bat_lbl <> nil then
    lv_label_set_text(shade_bat_lbl, PChar(txt));

  if chg <> 0 then
    fill_hex := BAT_CHARGE_GREEN
  else if soc >= 30 then
    fill_hex := BAT_GREEN
  else if soc >= 15 then
    fill_hex := BAT_AMBER
  else
    fill_hex := BAT_RED;

  fill_w := (soc * 22 + 50) div 100;
  if (soc > 0) and (fill_w < 2) then
    fill_w := 2;
  if fill_w > 22 then
    fill_w := 22;
  lv_obj_set_size(bat_fill, fill_w, 8);
  lv_obj_set_style_bg_color(bat_fill,
    ColorMake((fill_hex shr 16) and $FF, (fill_hex shr 8) and $FF,
      fill_hex and $FF), LV_STYLE_MAIN);

  if chg <> 0 then
    text_hex := BAT_CHARGE_GREEN
  else
    text_hex := BAT_TEXT;
  lv_obj_set_style_text_color(bat_pct_lbl,
    ColorMake((text_hex shr 16) and $FF, (text_hex shr 8) and $FF,
      text_hex and $FF), LV_STYLE_MAIN);
  writeln('BAT: soc=', soc, '% chg=', chg, ' current=', current_ma,
    ' mA voltage=', voltage_mv, ' mV');
end;

procedure BatteryWidgetCreate(parent: plv_obj_t);
var
  bat_box, icon_box, cap: plv_obj_t;
begin
  bat_box := FlexRow(parent, 5);
  lv_obj_set_size(bat_box, LV_SIZE_CONTENT, LV_SIZE_CONTENT);

  { percentage + charging bolt text, left of the battery icon }
  bat_pct_lbl := lv_label_create(bat_box);
  lv_obj_set_style_text_font(bat_pct_lbl, @lv_font_montserrat_14,
    LV_STYLE_MAIN);
  lv_obj_set_style_text_color(bat_pct_lbl,
    ColorMake((BAT_TEXT shr 16) and $FF, (BAT_TEXT shr 8) and $FF,
      BAT_TEXT and $FF), LV_STYLE_MAIN);
  lv_label_set_text(bat_pct_lbl, '--%');

  { fixed-geometry C-app battery shell + terminal nub (32x14) }
  icon_box := lv_obj_create(bat_box);
  FlexStripStyle(icon_box);
  lv_obj_remove_flag(icon_box, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_size(icon_box, 32, 14);

  { rounded cell-phone battery shell: 28x14, 2px border, 22x8 interior }
  bat_body := lv_obj_create(icon_box);
  lv_obj_set_pos(bat_body, 0, 0);
  lv_obj_set_size(bat_body, 28, 14);
  lv_obj_set_style_radius(bat_body, 4, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(bat_body,
    ColorMake((BAT_SHELL_BG shr 16) and $FF, (BAT_SHELL_BG shr 8) and $FF,
      BAT_SHELL_BG and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_border_width(bat_body, 2, LV_STYLE_MAIN);
  lv_obj_set_style_border_color(bat_body,
    ColorMake((BAT_SHELL_BORDER shr 16) and $FF, (BAT_SHELL_BORDER shr 8) and $FF,
      BAT_SHELL_BORDER and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_pad_all(bat_body, 1, LV_STYLE_MAIN);
  lv_obj_remove_flag(bat_body, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  { proportional inner charge level bar }
  bat_fill := lv_obj_create(bat_body);
  lv_obj_set_pos(bat_fill, 0, 0);
  lv_obj_set_size(bat_fill, 0, 8);
  lv_obj_set_style_radius(bat_fill, 2, LV_STYLE_MAIN);
  lv_obj_set_style_border_width(bat_fill, 0, LV_STYLE_MAIN);
  lv_obj_set_style_pad_all(bat_fill, 0, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(bat_fill,
    ColorMake((BAT_GREEN shr 16) and $FF, (BAT_GREEN shr 8) and $FF,
      BAT_GREEN and $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(bat_fill, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  { positive terminal cap nub on the right side of the shell }
  cap := lv_obj_create(icon_box);
  lv_obj_set_pos(cap, 29, 4);
  lv_obj_set_size(cap, 3, 6);
  lv_obj_set_style_radius(cap, 1, LV_STYLE_MAIN);
  lv_obj_set_style_border_width(cap, 0, LV_STYLE_MAIN);
  lv_obj_set_style_pad_all(cap, 0, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(cap,
    ColorMake((BAT_SHELL_BORDER shr 16) and $FF, (BAT_SHELL_BORDER shr 8) and $FF,
      BAT_SHELL_BORDER and $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(cap, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  BatteryWidgetUpdate;
end;

procedure TickCb(timer: pointer); cdecl;
var
  rev, util_rev: longword;
  need_paint: boolean;
  now_us: int64;
  pch: integer;
begin
  if canvas_buf = nil then
    exit;

  rev := APStoreRevision;
  util_rev := scanner.UtilRevision;

  { User-initiated view switch / drag repaint runs immediately. }
  if repaint_pending <> 0 then
  begin
    drawn_revision := rev;
    drawn_util_rev := util_rev;
    repaint_pending := 0;
    if Length(nets) = 0 then
      RefreshSnapshot;
    RepaintActive;
    exit;
  end;

  if shortint(ScannerBusy) <> last_scan_busy then
  begin
    last_scan_busy := shortint(ScannerBusy);
    if ScannerBusy <> 0 then
    begin
      lv_obj_set_style_bg_color(dot, ColorMake((SCAN_ON shr 16) and $FF,
        (SCAN_ON shr 8) and $FF, SCAN_ON and $FF), LV_STYLE_MAIN);
      if shade_dot <> nil then
        lv_obj_set_style_bg_color(shade_dot, ColorMake((SCAN_ON shr 16) and $FF,
          (SCAN_ON shr 8) and $FF, SCAN_ON and $FF), LV_STYLE_MAIN);
    end
    else
    begin
      lv_obj_set_style_bg_color(dot, ColorMake((SCAN_OFF shr 16) and $FF,
        (SCAN_OFF shr 8) and $FF, SCAN_OFF and $FF), LV_STYLE_MAIN);
      if shade_dot <> nil then
        lv_obj_set_style_bg_color(shade_dot, ColorMake((SCAN_OFF shr 16) and $FF,
          (SCAN_OFF shr 8) and $FF, SCAN_OFF and $FF), LV_STYLE_MAIN);
    end;
  end;

  now_us := esp_timer_get_time;
  if (last_bat_poll_us = 0) or (now_us - last_bat_poll_us >= 5000000) then
  begin
    last_bat_poll_us := now_us;
    BatteryWidgetUpdate;
  end;

  { Forced full redraw (after scan / after util sweep). Clear the flag
    only after paint so the scanner handshake WaitUiPainted can proceed. }
  if scanner.UtilNeedFullPaint <> 0 then
  begin
    drawn_revision := rev;
    drawn_util_rev := util_rev;
    repaint_pending := 0;
    RefreshSnapshot;
    if not chartsmodel.ChBand5G then
      RepaintActive;
    scanner.UtilNeedFullPaint := 0;
    exit;
  end;

  { Between dwells: patch only the channel strip that just finished. }
  if (scanner.UtilDeferPaint <> 0) and (scanner.UtilPatchCh <> 0) then
  begin
    pch := scanner.UtilPatchCh;
    if (active_view = 0) and (not chartsmodel.ChBand5G) then
    begin
      if Length(nets) = 0 then
        RefreshSnapshot;
      PatchChannelUtilColumn(Plot, pch,
        scanner.ChannelUtilPM(pch), nets);
      InvalidateChannelStrip(pch);
    end;
    scanner.UtilPatchCh := 0;
    drawn_util_rev := util_rev;
    exit;
  end;

  need_paint := (rev <> drawn_revision) or (util_rev <> drawn_util_rev);
  if need_paint and (scanner.UtilDeferPaint = 0) then
  begin
    drawn_revision := rev;
    drawn_util_rev := util_rev;
    RefreshSnapshot;
    if not chartsmodel.ChBand5G then
      RepaintActive;
  end;
end;

procedure SwitchView(v: integer); forward;
procedure PerformViewSwitch(v: integer); forward;
procedure ApplySpanPreset(mode: integer); forward;
procedure ShowQuickPanel(open: boolean); forward;

procedure UpdateShadeDraftSummary; forward;

procedure BarLeftClickCb(e: plv_event_t); cdecl;
begin
  ShowQuickPanel(True);
end;

procedure StyleViewBtn(btn: plv_obj_t; active: boolean);
var
  bg: longword;
  fg: longword;
begin
  if active then
  begin
    bg := TAB_ACTIVE;
    fg := TEXT_WHITE;
  end
  else
  begin
    bg := TAB_IDLE;
    fg := TEXT_DIM;
  end;
  lv_obj_set_style_bg_color(btn, ColorMake((bg shr 16) and $FF,
    (bg shr 8) and $FF, bg and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_text_color(lv_obj_get_child(btn, 0),
    ColorMake((fg shr 16) and $FF, (fg shr 8) and $FF, fg and $FF),
    LV_STYLE_MAIN);
end;

procedure SwitchView(v: integer);
var
  i: integer;
begin
  active_view := v;
  wa_gesture_set_state(active_view, Ord(quick_panel_open));
  if bar_view_lbl <> nil then
    lv_label_set_text(bar_view_lbl, VIEW_NAMES[v]);
  if shade_view_lbl <> nil then
    lv_label_set_text(shade_view_lbl, VIEW_NAMES[v]);
  for i := 0 to VIEW_COUNT - 1 do
    if shade_view_btns[i] <> nil then
      StyleViewBtn(shade_view_btns[i], i = v);
end;

procedure PerformViewSwitch(v: integer);
begin
  if (v < 0) or (v >= VIEW_COUNT) or (v = active_view) then
    exit;
  SwitchView(v);
  drawn_revision := APStoreRevision;
  drawn_util_rev := scanner.UtilRevision;
  repaint_pending := 0;
  if Length(nets) = 0 then
    RefreshSnapshot;
  RepaintActive;
end;

{ ---- Pull-down shade candidate helpers & callbacks ---- }

function FormatBssid(const b: TBssid): string;
const
  HEX: array[0..15] of char = '0123456789ABCDEF';
var
  i: integer;
begin
  SetLength(Result, 17);
  for i := 0 to 5 do
  begin
    Result[i * 3 + 1] := HEX[b[i] shr 4];
    Result[i * 3 + 2] := HEX[b[i] and $0F];
    if i < 5 then
      Result[i * 3 + 3] := ':';
  end;
end;

function DisplaySsid(const s: string): string;
begin
  if s = '' then
    Result := '<Hidden>'
  else
    Result := s;
end;

function SsidInFilter(const s: string; const f: TApFilter): boolean;
var
  i: integer;
begin
  for i := 0 to Length(f.ssids) - 1 do
    if f.ssids[i] = s then
      exit(True);
  Result := False;
end;

function BssidInFilter(const b: TBssid; const f: TApFilter): boolean;
var
  i: integer;
begin
  for i := 0 to Length(f.bssids) - 1 do
    if APBssidEqual(f.bssids[i], b) then
      exit(True);
  Result := False;
end;

function CountCheckedSsids: integer;
var
  i: integer;
begin
  Result := 0;
  for i := 0 to Length(ssid_cands) - 1 do
    if ssid_cands[i].checked then
      Inc(Result);
end;

function CountCheckedBssids: integer;
var
  i: integer;
begin
  Result := 0;
  for i := 0 to Length(bssid_cands) - 1 do
    if bssid_cands[i].checked then
      Inc(Result);
end;

procedure StyleFloorBtns;
var
  rf: TRssiFloor;
begin
  for rf := Low(TRssiFloor) to High(TRssiFloor) do
    if floor_btns[rf] <> nil then
      StyleViewBtn(floor_btns[rf], rf = draft_floor);
end;

procedure StyleModeCards;
var
  n_ssid, n_bssid: integer;
  sub: string;
begin
  n_ssid := CountCheckedSsids;
  n_bssid := CountCheckedBssids;

  if draft_mode = fmSsid then
  begin
    lv_obj_set_style_bg_color(card_ssid, ColorMake((SHADE_CARD_ON shr 16) and $FF,
      (SHADE_CARD_ON shr 8) and $FF, SHADE_CARD_ON and $FF), LV_STYLE_MAIN);
    lv_obj_set_style_border_width(card_ssid, 2, LV_STYLE_MAIN);
    lv_obj_set_style_border_color(card_ssid, ColorMake((FILTER_ACCENT shr 16) and $FF,
      (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN);
    sub := IntToStr(n_ssid) + ' selected';
    lv_label_set_text(card_ssid_sub, PChar(sub));
    lv_obj_set_style_text_color(card_ssid_sub, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);

    lv_obj_set_style_bg_color(card_bssid, ColorMake((SHADE_CARD_OFF shr 16) and $FF,
      (SHADE_CARD_OFF shr 8) and $FF, SHADE_CARD_OFF and $FF), LV_STYLE_MAIN);
    lv_obj_set_style_border_width(card_bssid, 1, LV_STYLE_MAIN);
    lv_obj_set_style_border_color(card_bssid, ColorMake((SHADE_DIVIDER shr 16) and $FF,
      (SHADE_DIVIDER shr 8) and $FF, SHADE_DIVIDER and $FF), LV_STYLE_MAIN);
    lv_label_set_text(card_bssid_sub, 'not in use');
    lv_obj_set_style_text_color(card_bssid_sub, ColorMake((TEXT_DIM shr 16) and $FF,
      (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);
  end
  else
  begin
    lv_obj_set_style_bg_color(card_bssid, ColorMake((SHADE_CARD_ON shr 16) and $FF,
      (SHADE_CARD_ON shr 8) and $FF, SHADE_CARD_ON and $FF), LV_STYLE_MAIN);
    lv_obj_set_style_border_width(card_bssid, 2, LV_STYLE_MAIN);
    lv_obj_set_style_border_color(card_bssid, ColorMake((FILTER_ACCENT shr 16) and $FF,
      (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN);
    sub := IntToStr(n_bssid) + ' selected';
    lv_label_set_text(card_bssid_sub, PChar(sub));
    lv_obj_set_style_text_color(card_bssid_sub, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);

    lv_obj_set_style_bg_color(card_ssid, ColorMake((SHADE_CARD_OFF shr 16) and $FF,
      (SHADE_CARD_OFF shr 8) and $FF, SHADE_CARD_OFF and $FF), LV_STYLE_MAIN);
    lv_obj_set_style_border_width(card_ssid, 1, LV_STYLE_MAIN);
    lv_obj_set_style_border_color(card_ssid, ColorMake((SHADE_DIVIDER shr 16) and $FF,
      (SHADE_DIVIDER shr 8) and $FF, SHADE_DIVIDER and $FF), LV_STYLE_MAIN);
    lv_label_set_text(card_ssid_sub, 'not in use');
    lv_obj_set_style_text_color(card_ssid_sub, ColorMake((TEXT_DIM shr 16) and $FF,
      (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);
  end;
end;

function CandidateLeftText(idx: integer): string;
var
  prefix, name_str: string;
begin
  if draft_mode = fmSsid then
  begin
    if ssid_cands[idx].checked then
      prefix := '[' + LV_SYMBOL_OK + '] '
    else
      prefix := '[  ] ';
    Result := prefix + DisplaySsid(ssid_cands[idx].ssid);
  end
  else
  begin
    if bssid_cands[idx].checked then
      prefix := '[' + LV_SYMBOL_OK + '] '
    else
      prefix := '[  ] ';
    if bssid_cands[idx].present then
    begin
      name_str := DisplaySsid(bssid_cands[idx].ssid);
      if Length(name_str) > 12 then
        name_str := Copy(name_str, 1, 12);
      Result := prefix + FormatBssid(bssid_cands[idx].bssid) + ' ' + name_str;
    end
    else
      Result := prefix + FormatBssid(bssid_cands[idx].bssid);
  end;
end;

procedure StyleCandidateRow(idx: integer);
var
  chk: boolean;
  bg: longword;
  txt: string;
begin
  if (idx < 0) or (idx >= Length(cand_row_objs)) then
    exit;
  if draft_mode = fmSsid then
    chk := ssid_cands[idx].checked
  else
    chk := bssid_cands[idx].checked;

  if chk then
    bg := SHADE_ROW_ON
  else
    bg := SHADE_ROW_OFF;

  lv_obj_set_style_bg_color(cand_row_objs[idx], ColorMake((bg shr 16) and $FF,
    (bg shr 8) and $FF, bg and $FF), LV_STYLE_MAIN);
  txt := CandidateLeftText(idx);
  lv_label_set_text(cand_left_lbls[idx], PChar(txt));
end;

procedure CandRowClickCb(e: plv_event_t); cdecl;
var
  idx: integer;
begin
  idx := PtrInt(lv_event_get_user_data(e));
  if draft_mode = fmSsid then
  begin
    if (idx < 0) or (idx >= Length(ssid_cands)) then
      exit;
    ssid_cands[idx].checked := not ssid_cands[idx].checked;
  end
  else
  begin
    if (idx < 0) or (idx >= Length(bssid_cands)) then
      exit;
    bssid_cands[idx].checked := not bssid_cands[idx].checked;
  end;
  StyleCandidateRow(idx);
  StyleModeCards;
  UpdateShadeDraftSummary;
end;

{ Lightweight candidate list (DESIGN.md 4.2, C): build ONLY the active mode's
  rows, <=3 LVGL objects per row (clickable row + left label + right label). }
procedure RebuildCandidateRows;
var
  i, n: integer;
  row, l_lbl, r_lbl: plv_obj_t;
  l_txt, r_txt: string;
  is_pres: boolean;
begin
  if shade_list = nil then
    exit;
  lv_obj_clean(shade_list);
  if draft_mode = fmSsid then
    n := Length(ssid_cands)
  else
    n := Length(bssid_cands);

  SetLength(cand_row_objs, n);
  SetLength(cand_left_lbls, n);

  if n = 0 then
  begin
    l_lbl := lv_label_create(shade_list);
    lv_obj_set_style_text_font(l_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
    lv_obj_set_style_text_color(l_lbl, ColorMake((TEXT_DIM shr 16) and $FF,
      (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);
    lv_label_set_text(l_lbl, 'No APs scanned yet');
    exit;
  end;

  for i := 0 to n - 1 do
  begin
    row := FlexRow(shade_list, 6);
    FlexSpaceBetween(row, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_size(row, 448, 34);
    lv_obj_set_style_pad_hor(row, 10, LV_STYLE_MAIN);
    lv_obj_set_style_radius(row, 6, LV_STYLE_MAIN);
    lv_obj_set_style_bg_opa(row, LV_OPA_COVER, LV_STYLE_MAIN);
    lv_obj_add_flag(row, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(row, @CandRowClickCb, LV_EVENT_CLICKED, pointer(PtrInt(i)));

    l_lbl := lv_label_create(row);
    lv_obj_set_style_text_font(l_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
    lv_obj_remove_flag(l_lbl, LV_OBJ_FLAG_CLICKABLE);
    l_txt := CandidateLeftText(i);
    lv_label_set_text(l_lbl, PChar(l_txt));

    r_lbl := lv_label_create(row);
    lv_obj_set_style_text_font(r_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
    lv_obj_remove_flag(r_lbl, LV_OBJ_FLAG_CLICKABLE);

    if draft_mode = fmSsid then
    begin
      is_pres := ssid_cands[i].present;
      if is_pres then
        r_txt := 'x' + IntToStr(ssid_cands[i].ap_count) + '  ' +
                 IntToStr(ssid_cands[i].strongest_rssi) + ' dBm'
      else
        r_txt := 'not seen';
    end
    else
    begin
      is_pres := bssid_cands[i].present;
      if is_pres then
        r_txt := IntToStr(bssid_cands[i].rssi) + ' dBm'
      else
        r_txt := 'not seen';
    end;

    lv_label_set_text(r_lbl, PChar(r_txt));
    if is_pres then
    begin
      lv_obj_set_style_text_color(l_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
      lv_obj_set_style_text_color(r_lbl, ColorMake((TEXT_DIM shr 16) and $FF,
        (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);
    end
    else
    begin
      lv_obj_set_style_text_color(l_lbl, ColorMake((TEXT_DIM shr 16) and $FF,
        (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);
      lv_obj_set_style_text_color(r_lbl, ColorMake($F5, $9E, $0B), LV_STYLE_MAIN);
    end;

    cand_row_objs[i] := row;
    cand_left_lbls[i] := l_lbl;
    StyleCandidateRow(i);
  end;
end;

procedure BuildCandidatesOnOpen;
var
  all_aps: TAPEntries;
  cur_f: TApFilter;
  i, j, n_all: integer;
  found: boolean;
  r: shortint;
begin
  n_all := APStoreCopyAll(all_aps);
  APStoreGetFilter(cur_f);

  draft_floor := cur_f.rssi_floor;
  if Length(cur_f.bssids) > 0 then
    draft_mode := fmBssid
  else
    draft_mode := fmSsid;

  { 1. SSID candidates: group live APs strongest-first, then append persisted "not seen" }
  SetLength(ssid_cands, 0);
  for i := 0 to n_all - 1 do
  begin
    r := APLatestRssi(all_aps[i]);
    found := False;
    for j := 0 to Length(ssid_cands) - 1 do
      if ssid_cands[j].ssid = all_aps[i].ssid then
      begin
        Inc(ssid_cands[j].ap_count);
        if r > ssid_cands[j].strongest_rssi then
          ssid_cands[j].strongest_rssi := r;
        found := True;
        break;
      end;
    if not found then
    begin
      SetLength(ssid_cands, Length(ssid_cands) + 1);
      j := High(ssid_cands);
      ssid_cands[j].ssid := all_aps[i].ssid;
      ssid_cands[j].ap_count := 1;
      ssid_cands[j].strongest_rssi := r;
      ssid_cands[j].present := True;
      ssid_cands[j].checked := SsidInFilter(all_aps[i].ssid, cur_f);
    end;
  end;
  for i := 0 to Length(cur_f.ssids) - 1 do
  begin
    found := False;
    for j := 0 to Length(ssid_cands) - 1 do
      if ssid_cands[j].ssid = cur_f.ssids[i] then
      begin
        ssid_cands[j].checked := True;
        found := True;
        break;
      end;
    if not found then
    begin
      SetLength(ssid_cands, Length(ssid_cands) + 1);
      j := High(ssid_cands);
      ssid_cands[j].ssid := cur_f.ssids[i];
      ssid_cands[j].ap_count := 0;
      ssid_cands[j].strongest_rssi := AP_RSSI_NONE;
      ssid_cands[j].present := False;
      ssid_cands[j].checked := True;
    end;
  end;

  { 2. BSSID candidates: every live AP strongest-first, then persisted "not seen" }
  SetLength(bssid_cands, n_all);
  for i := 0 to n_all - 1 do
  begin
    bssid_cands[i].bssid := all_aps[i].bssid;
    bssid_cands[i].ssid := all_aps[i].ssid;
    bssid_cands[i].rssi := APLatestRssi(all_aps[i]);
    bssid_cands[i].present := True;
    bssid_cands[i].checked := BssidInFilter(all_aps[i].bssid, cur_f);
  end;
  for i := 0 to Length(cur_f.bssids) - 1 do
  begin
    found := False;
    for j := 0 to Length(bssid_cands) - 1 do
      if APBssidEqual(bssid_cands[j].bssid, cur_f.bssids[i]) then
      begin
        bssid_cands[j].checked := True;
        found := True;
        break;
      end;
    if not found then
    begin
      SetLength(bssid_cands, Length(bssid_cands) + 1);
      j := High(bssid_cands);
      bssid_cands[j].bssid := cur_f.bssids[i];
      bssid_cands[j].ssid := '';
      bssid_cands[j].rssi := AP_RSSI_NONE;
      bssid_cands[j].present := False;
      bssid_cands[j].checked := True;
    end;
  end;
end;

procedure FloorBtnCb(e: plv_event_t); cdecl;
begin
  draft_floor := TRssiFloor(PtrInt(lv_event_get_user_data(e)));
  StyleFloorBtns;
  UpdateShadeDraftSummary;
end;

procedure ModeCardCb(e: plv_event_t); cdecl;
var
  next_mode: TFilterMode;
begin
  next_mode := TFilterMode(PtrInt(lv_event_get_user_data(e)));
  if next_mode = draft_mode then
    exit;
  draft_mode := next_mode;
  StyleModeCards;
  RebuildCandidateRows;
  UpdateShadeDraftSummary;
end;

{ WYSIWYG Filter commit (A, B1, F5): NVS write runs BEFORE chart redraw;
  shade stays open until user swipes up. }
procedure BuildDraftFilter(out out_f: TApFilter);
var
  i: integer;
begin
  out_f := APFilterEmpty;
  out_f.rssi_floor := draft_floor;
  if draft_mode = fmSsid then
  begin
    for i := 0 to Length(ssid_cands) - 1 do
      if ssid_cands[i].checked and (Length(out_f.ssids) < AP_FILTER_MAX_ITEMS) then
      begin
        SetLength(out_f.ssids, Length(out_f.ssids) + 1);
        out_f.ssids[High(out_f.ssids)] := ssid_cands[i].ssid;
      end;
  end
  else
  begin
    for i := 0 to Length(bssid_cands) - 1 do
      if bssid_cands[i].checked and (Length(out_f.bssids) < AP_FILTER_MAX_ITEMS) then
      begin
        SetLength(out_f.bssids, Length(out_f.bssids) + 1);
        out_f.bssids[High(out_f.bssids)] := bssid_cands[i].bssid;
      end;
  end;
end;

procedure UpdateShadeDraftSummary;
var
  df: TApFilter;
  txt: string;
  active: boolean;
begin
  if shade_flt_lbl = nil then
    exit;
  BuildDraftFilter(df);
  active := APFilterIsActive(df);
  if active then
    txt := FilterSummaryText(df)
  else
    txt := 'WiFi Analyzer';
  lv_label_set_text(shade_flt_lbl, PChar(txt));
  if active then
    lv_obj_set_style_text_color(shade_flt_lbl,
      ColorMake((FILTER_ACCENT shr 16) and $FF,
        (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN)
  else
    lv_obj_set_style_text_color(shade_flt_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
end;

{ WYSIWYG auto-commit on shade dismiss (NVS write runs BEFORE chart redraw;
  unchanged filter skips NVS write). }
procedure CommitDraftFilter;
var
  new_f: TApFilter;
  t0, dt_us: int64;
begin
  BuildDraftFilter(new_f);
  t0 := esp_timer_get_time;
  FilterStoreApply(new_f);
  dt_us := esp_timer_get_time - t0;
  writeln('FILTER: I commit-on-dismiss took ', LongInt(dt_us), ' us (mode=', Ord(draft_mode),
    ' ssids=', Length(new_f.ssids), ' bssids=', Length(new_f.bssids),
    ' floor=', Ord(new_f.rssi_floor), ')');
  RefreshSnapshot;
  RepaintActive;
end;

{ Reset Filter action button: clears all draft checks in both tabs, removes
  "not seen" entries, resets signal floor to Off; takes effect automatically
  when shade is dismissed (or via Clear & Scan). }
procedure ResetDraftFilter;
var
  i, w: integer;
begin
  draft_floor := rfOff;
  w := 0;
  for i := 0 to Length(ssid_cands) - 1 do
    if ssid_cands[i].present then
    begin
      ssid_cands[w] := ssid_cands[i];
      ssid_cands[w].checked := False;
      Inc(w);
    end;
  SetLength(ssid_cands, w);

  w := 0;
  for i := 0 to Length(bssid_cands) - 1 do
    if bssid_cands[i].present then
    begin
      bssid_cands[w] := bssid_cands[i];
      bssid_cands[w].checked := False;
      Inc(w);
    end;
  SetLength(bssid_cands, w);

  StyleFloorBtns;
  StyleModeCards;
  RebuildCandidateRows;
  UpdateShadeDraftSummary;
  writeln('FILTER: I draft reset (will commit on shade dismiss)');
end;

procedure ShowQuickPanel(open: boolean);
var
  t0, dt_us: int64;
  sram_before, sram_after: longword;
begin
  if quick_panel = nil then
    exit;
  if open = quick_panel_open then
    exit;
  quick_panel_open := open;
  wa_gesture_set_state(active_view, Ord(quick_panel_open));
  if open then
  begin
    sram_before := wa_free_internal_sram;
    t0 := esp_timer_get_time;
    BuildCandidatesOnOpen;
    StyleFloorBtns;
    StyleModeCards;
    RebuildCandidateRows;
    UpdateStatusBarText;
    UpdateShadeDraftSummary;
    if shade_bat_lbl <> nil then
      lv_label_set_text(shade_bat_lbl, PChar(last_bat_txt));
    lv_obj_scroll_to_y(shade_scroll, 0, 0);
    lv_obj_remove_flag(quick_panel, LV_OBJ_FLAG_HIDDEN);
    dt_us := esp_timer_get_time - t0;
    sram_after := wa_free_internal_sram;
    writeln('SHADE: open took ', LongInt(dt_us), ' us (rows=', Length(cand_row_objs),
      ', internal SRAM ', sram_before, ' -> ', sram_after, ' B)');
  end
  else
  begin
    { Commit WYSIWYG draft filter BEFORE hiding & repainting chart }
    CommitDraftFilter;
    lv_obj_add_flag(quick_panel, LV_OBJ_FLAG_HIDDEN);
    if shade_list <> nil then
      lv_obj_clean(shade_list);
    SetLength(cand_row_objs, 0);
    SetLength(cand_left_lbls, 0);
    SetLength(ssid_cands, 0);
    SetLength(bssid_cands, 0);
    writeln('SHADE: closed (internal SRAM ', wa_free_internal_sram, ' B)');
  end;
end;

procedure StyleQuickSpanBtns(mode: integer);
var
  i: integer;
begin
  active_span_mode := mode;
  for i := 0 to 2 do
    if quick_span_btns[i] <> nil then
      StyleViewBtn(quick_span_btns[i], i = mode);
end;

procedure ApplySpanPreset(mode: integer);
begin
  if (mode = 2) and (not ENABLE_5G_VIEW) then
    exit;
  StyleQuickSpanBtns(mode);
  case mode of
    0: SetChBand5G(false);
    1:
    begin
      SetChBand5G(false);
      SetChViewport(1.0, 7.0, 0.5, 13.5);
    end;
    2: SetChBand5G(true);
  end;
  last_drawn_v0 := ChViewStart;
  SwitchView(0);
  if Length(nets) = 0 then
    RefreshSnapshot;
  RepaintActive;
end;

procedure ClearHistoryAndRescan;
begin
  scanner.ScannerRequestRescan;
  SetLength(snap, 0);
  snap_total := 0;
  SetLength(nets, 0);
  last_vis_count := -1;
  last_tot_count := -1;
  drawn_revision := APStoreRevision;
  drawn_util_rev := scanner.UtilRevision;
  repaint_pending := 0;
  RepaintActive;
end;

{ Options keep shade open; Clear & Scan commits current filter, rescans, and dismisses. }
procedure QuickActionCb(e: plv_event_t); cdecl;
var
  act: integer;
begin
  act := PtrInt(lv_event_get_user_data(e));
  case act of
    0, 1, 2: ApplySpanPreset(act);       { Option: band/span -> keep open }
    4:       PerformViewSwitch(0);       { Option: CH -> keep open }
    5:       PerformViewSwitch(1);       { Option: HIST -> keep open }
    3:                                   { Action: Clear & Scan -> commit + rescan + dismiss }
    begin
      ShowQuickPanel(False);
      ClearHistoryAndRescan;
    end;
    6:       ResetDraftFilter;           { Action: Reset Filter -> clears draft, commits on dismiss }
  end;
end;

procedure OnCanvasGesture(gtype, x, y, dx, dy: cint32); cdecl;
var
  plot_w: integer;
  span, dval: Single;
begin
  case gtype of
    WA_GESTURE_SWIPE_DOWN:
    begin
      writeln('GESTURE: SWIPE_DOWN -> Android shade open');
      ShowQuickPanel(true);
    end;
    WA_GESTURE_SWIPE_UP:
    begin
      if quick_panel_open then
      begin
        writeln('GESTURE: SWIPE_UP -> Android shade close');
        ShowQuickPanel(false);
      end;
    end;
    WA_GESTURE_SWIPE_LEFT, WA_GESTURE_SWIPE_RIGHT:
    begin
      if not quick_panel_open then
      begin
        writeln('GESTURE: EDGE_SWIPE dir=', gtype, ' -> switch view to ', 1 - active_view);
        PerformViewSwitch(1 - active_view);
      end;
    end;
    WA_GESTURE_DRAG_BEGIN:
    begin
      if (active_view = 0) and (not quick_panel_open) then
      begin
        drag_start_v0 := ChViewStart;
        drag_start_v1 := ChViewEnd;
        last_drawn_v0 := ChViewStart;
        writeln('GESTURE: DRAG_BEGIN ch_view=[', Round(drag_start_v0), '..', Round(drag_start_v1), ']');
      end;
    end;
    WA_GESTURE_DRAG_MOVE:
    begin
      if (active_view = 0) and (not quick_panel_open) then
      begin
        plot_w := CANVAS_W - CH_ML - CH_MR;
        span := drag_start_v1 - drag_start_v0;
        dval := -dx * span / plot_w;
        SetChViewport(drag_start_v0 + dval, drag_start_v1 + dval, ChScrollMin, ChScrollMax);
        if Abs(ChViewStart - last_drawn_v0) >= 0.08 then
        begin
          last_drawn_v0 := ChViewStart;
          repaint_pending := 1;
        end;
      end;
    end;
    WA_GESTURE_DRAG_END:
    begin
      if (active_view = 0) and (not quick_panel_open) then
      begin
        if Abs(ChViewStart - last_drawn_v0) >= 0.01 then
        begin
          last_drawn_v0 := ChViewStart;
          RepaintActive;
        end;
        writeln('GESTURE: DRAG_END ch_view=[', Round(ChViewStart), '..', Round(ChViewEnd), ']');
      end;
    end;
    WA_GESTURE_DOUBLE_TAP:
    begin
      if not quick_panel_open then
      begin
        writeln('GESTURE: DOUBLE_TAP -> Clear history and rescan');
        ClearHistoryAndRescan;
      end;
    end;
  end;
end;

procedure UIStart;
var
  i: integer;
  rf: TRssiFloor;
  btn_lbl, title, bar_mid: plv_obj_t;
  shade_hdr, hdr_mid: plv_obj_t;
  row1, row2, act_row, flr_row, mode_row, div_line: plv_obj_t;
  btn, handle_bar, pill: plv_obj_t;
  empty_txt: string;
begin
  lv_obj_set_style_bg_color(lv_screen_active,
    ColorMake((SCREEN_BG shr 16) and $FF, (SCREEN_BG shr 8) and $FF,
      SCREEN_BG and $FF), LV_STYLE_MAIN);

  { ---- status bar (display-only 3-segment flex, 26 px edge inset >= 24 px) ---- }
  bar := FlexRow(lv_screen_active, 8);
  FlexSpaceBetween(bar, LV_FLEX_ALIGN_CENTER);
  lv_obj_set_pos(bar, BAR_X, BAR_Y);
  lv_obj_set_size(bar, BAR_W, BAR_H);
  lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(bar, ColorMake((BAR_BG shr 16) and $FF,
    (BAR_BG shr 8) and $FF, BAR_BG and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_pad_hor(bar, 22, LV_STYLE_MAIN);

  { Left: placeholder or compact filter summary (tap opens pull-down shade) }
  bar_left_lbl := lv_label_create(bar);
  lv_obj_set_style_text_font(bar_left_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(bar_left_lbl, 'WiFi Analyzer');
  lv_obj_set_style_text_color(bar_left_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  lv_obj_add_flag(bar_left_lbl, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_event_cb(bar_left_lbl, @BarLeftClickCb, LV_EVENT_CLICKED, nil);

  { Center: scan dot + atomic AP count + battery widget }
  bar_mid := FlexRow(bar, 8);
  lv_obj_set_size(bar_mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);

  dot := lv_obj_create(bar_mid);
  FlexStripStyle(dot);
  lv_obj_set_size(dot, 10, 10);
  lv_obj_set_style_radius(dot, 5, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(dot, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(dot, ColorMake((SCAN_OFF shr 16) and $FF,
    (SCAN_OFF shr 8) and $FF, SCAN_OFF and $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(dot, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  ap_label := lv_label_create(bar_mid);
  lv_obj_set_style_text_font(ap_label, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(ap_label, 'AP: 0');
  lv_obj_set_style_text_color(ap_label,
    ColorMake((TEXT_DIM shr 16) and $FF, (TEXT_DIM shr 8) and $FF,
      TEXT_DIM and $FF), LV_STYLE_MAIN);

  BatteryWidgetCreate(bar_mid);

  { Right: display-only current view name (CH / HIST; switching via shade) }
  bar_view_lbl := lv_label_create(bar);
  lv_obj_set_style_text_font(bar_view_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(bar_view_lbl, VIEW_NAMES[0]);
  lv_obj_set_style_text_color(bar_view_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);

  { ---- chart canvas ---- }
  canvas_obj := lv_canvas_create(lv_screen_active);
  lv_canvas_set_buffer(canvas_obj, canvas_buf, CANVAS_W, CANVAS_H,
    LV_COLOR_FORMAT_ARGB8888);
  lv_obj_remove_flag(canvas_obj, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_style_pad_all(canvas_obj, 0, LV_STYLE_MAIN);
  lv_obj_set_style_border_width(canvas_obj, 0, LV_STYLE_MAIN);
  lv_obj_set_pos(canvas_obj, CANVAS_X, CANVAS_Y);
  lv_obj_set_size(canvas_obj, CANVAS_W, CANVAS_H);

  { ---- empty filtered view notice (shown only when filter active & 0 APs) ---- }
  empty_lbl := lv_label_create(canvas_obj);
  lv_obj_set_style_text_font(empty_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_obj_set_style_text_color(empty_lbl,
    ColorMake((TEXT_DIM shr 16) and $FF, (TEXT_DIM shr 8) and $FF,
      TEXT_DIM and $FF), LV_STYLE_MAIN);
  empty_txt := '0 AP ' + LV_SYMBOL_BULLET + ' Filtered';
  lv_label_set_text(empty_lbl, PChar(empty_txt));
  lv_obj_center(empty_lbl);
  lv_obj_add_flag(empty_lbl, LV_OBJ_FLAG_HIDDEN);

  { ---- overlay label pool ---- }
  for i := 0 to N_LABELS - 1 do
  begin
    label_pool[i] := lv_label_create(canvas_obj);
    lv_obj_set_style_text_font(label_pool[i], @lv_font_montserrat_14,
      LV_STYLE_MAIN);
    lv_label_set_text(label_pool[i], '');
    lv_obj_add_flag(label_pool[i], LV_OBJ_FLAG_HIDDEN);
  end;

  { ---- full-screen Android pull-down shade (0..480, covers status bar) ---- }
  quick_panel := FlexCol(lv_screen_active, 0);
  lv_obj_set_pos(quick_panel, 0, 0);
  lv_obj_set_size(quick_panel, SCREEN_W, SCREEN_H);
  lv_obj_set_style_bg_opa(quick_panel, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(quick_panel, ColorMake((SHADE_BG shr 16) and $FF,
    (SHADE_BG shr 8) and $FF, SHADE_BG and $FF), LV_STYLE_MAIN);
  lv_obj_add_flag(quick_panel, LV_OBJ_FLAG_HIDDEN);

  { 1) Shade top status header (display-only, mirrors status bar) }
  shade_hdr := FlexRow(quick_panel, 8);
  FlexSpaceBetween(shade_hdr, LV_FLEX_ALIGN_CENTER);
  lv_obj_set_size(shade_hdr, SCREEN_W, 42);
  lv_obj_set_style_bg_opa(shade_hdr, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(shade_hdr, ColorMake((SHADE_HDR_BG shr 16) and $FF,
    (SHADE_HDR_BG shr 8) and $FF, SHADE_HDR_BG and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_pad_hor(shade_hdr, 24, LV_STYLE_MAIN);

  shade_flt_lbl := lv_label_create(shade_hdr);
  lv_obj_set_style_text_font(shade_flt_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(shade_flt_lbl, 'WiFi Analyzer');
  lv_obj_set_style_text_color(shade_flt_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);

  hdr_mid := FlexRow(shade_hdr, 8);
  lv_obj_set_size(hdr_mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);

  shade_dot := lv_obj_create(hdr_mid);
  FlexStripStyle(shade_dot);
  lv_obj_set_size(shade_dot, 10, 10);
  lv_obj_set_style_radius(shade_dot, 5, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(shade_dot, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(shade_dot, ColorMake((SCAN_OFF shr 16) and $FF,
    (SCAN_OFF shr 8) and $FF, SCAN_OFF and $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(shade_dot, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  shade_ap_lbl := lv_label_create(hdr_mid);
  lv_obj_set_style_text_font(shade_ap_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(shade_ap_lbl, 'AP: 0');
  lv_obj_set_style_text_color(shade_ap_lbl, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  shade_bat_lbl := lv_label_create(hdr_mid);
  lv_obj_set_style_text_font(shade_bat_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(shade_bat_lbl, '--%');
  lv_obj_set_style_text_color(shade_bat_lbl, ColorMake((BAT_TEXT shr 16) and $FF,
    (BAT_TEXT shr 8) and $FF, BAT_TEXT and $FF), LV_STYLE_MAIN);

  shade_view_lbl := lv_label_create(shade_hdr);
  lv_obj_set_style_text_font(shade_view_lbl, @lv_font_montserrat_14, LV_STYLE_MAIN);
  lv_label_set_text(shade_view_lbl, VIEW_NAMES[0]);
  lv_obj_set_style_text_color(shade_view_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);

  { 2) Scrollable middle body: Options | Actions | Filter Settings }
  shade_scroll := FlexCol(quick_panel, 8, True);
  FlexGrow(shade_scroll, 1);
  lv_obj_set_size(shade_scroll, SCREEN_W, 0);
  lv_obj_set_style_pad_hor(shade_scroll, 16, LV_STYLE_MAIN);
  lv_obj_set_style_pad_ver(shade_scroll, 8, LV_STYLE_MAIN);

  { ---- Options section (toggles; keep shade open) ---- }
  title := lv_label_create(shade_scroll);
  lv_label_set_text(title, 'View & Band Options');
  lv_obj_set_style_text_color(title, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  row1 := FlexRow(shade_scroll, 6);
  lv_obj_set_size(row1, 448, 34);
  for i := 0 to 2 do
  begin
    if (i = 2) and (not ENABLE_5G_VIEW) then
    begin
      quick_span_btns[i] := nil;
      continue;
    end;
    quick_span_btns[i] := lv_button_create(row1);
    FlexGrow(quick_span_btns[i], 1);
    lv_obj_set_size(quick_span_btns[i], 0, 34);
    lv_obj_set_style_pad_all(quick_span_btns[i], 0, LV_STYLE_MAIN);
    lv_obj_add_event_cb(quick_span_btns[i], @QuickActionCb, LV_EVENT_CLICKED,
      pointer(PtrInt(i)));
    btn_lbl := lv_label_create(quick_span_btns[i]);
    case i of
      0: lv_label_set_text(btn_lbl, '2.4G (1-13)');
      1: lv_label_set_text(btn_lbl, '2.4G Zoom');
      2: lv_label_set_text(btn_lbl, '5G (36-165)');
    end;
    lv_obj_center(btn_lbl);
  end;
  StyleQuickSpanBtns(0);

  row2 := FlexRow(shade_scroll, 6);
  lv_obj_set_size(row2, 448, 34);
  for i := 0 to VIEW_COUNT - 1 do
  begin
    shade_view_btns[i] := lv_button_create(row2);
    FlexGrow(shade_view_btns[i], 1);
    lv_obj_set_size(shade_view_btns[i], 0, 34);
    lv_obj_set_style_pad_all(shade_view_btns[i], 0, LV_STYLE_MAIN);
    lv_obj_add_event_cb(shade_view_btns[i], @QuickActionCb, LV_EVENT_CLICKED,
      pointer(PtrInt(4 + i)));
    btn_lbl := lv_label_create(shade_view_btns[i]);
    if i = 0 then
      lv_label_set_text(btn_lbl, 'Channel (CH)')
    else
      lv_label_set_text(btn_lbl, 'History (HIST)');
    lv_obj_center(btn_lbl);
    StyleViewBtn(shade_view_btns[i], i = 0);
  end;

  { Divider between Options and Actions }
  div_line := lv_obj_create(shade_scroll);
  FlexStripStyle(div_line);
  lv_obj_set_size(div_line, 448, 1);
  lv_obj_set_style_bg_opa(div_line, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(div_line, ColorMake((SHADE_DIVIDER shr 16) and $FF,
    (SHADE_DIVIDER shr 8) and $FF, SHADE_DIVIDER and $FF), LV_STYLE_MAIN);

  { ---- Actions section (imperative commands, distinct styling) ---- }
  title := lv_label_create(shade_scroll);
  lv_label_set_text(title, 'Actions');
  lv_obj_set_style_text_color(title, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  act_row := FlexRow(shade_scroll, 8);
  lv_obj_set_size(act_row, 448, 36);

  btn := lv_button_create(act_row);
  FlexGrow(btn, 1);
  lv_obj_set_size(btn, 0, 36);
  lv_obj_set_style_pad_all(btn, 0, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(btn, ColorMake((SHADE_ACTION_BG shr 16) and $FF,
    (SHADE_ACTION_BG shr 8) and $FF, SHADE_ACTION_BG and $FF), LV_STYLE_MAIN);
  lv_obj_set_style_border_width(btn, 1, LV_STYLE_MAIN);
  lv_obj_set_style_border_color(btn, ColorMake((FILTER_ACCENT shr 16) and $FF,
    (FILTER_ACCENT shr 8) and $FF, FILTER_ACCENT and $FF), LV_STYLE_MAIN);
  lv_obj_add_event_cb(btn, @QuickActionCb, LV_EVENT_CLICKED, pointer(PtrInt(3)));
  btn_lbl := lv_label_create(btn);
  lv_label_set_text(btn_lbl, 'Clear & Scan');
  lv_obj_set_style_text_color(btn_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  lv_obj_center(btn_lbl);

  btn := lv_button_create(act_row);
  FlexGrow(btn, 1);
  lv_obj_set_size(btn, 0, 36);
  lv_obj_set_style_pad_all(btn, 0, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(btn, ColorMake((SHADE_RESET_BG shr 16) and $FF,
    (SHADE_RESET_BG shr 8) and $FF, SHADE_RESET_BG and $FF), LV_STYLE_MAIN);
  lv_obj_add_event_cb(btn, @QuickActionCb, LV_EVENT_CLICKED, pointer(PtrInt(6)));
  btn_lbl := lv_label_create(btn);
  lv_label_set_text(btn_lbl, 'Reset Filter');
  lv_obj_set_style_text_color(btn_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  lv_obj_center(btn_lbl);

  { Divider 1 }
  div_line := lv_obj_create(shade_scroll);
  FlexStripStyle(div_line);
  lv_obj_set_size(div_line, 448, 1);
  lv_obj_set_style_bg_opa(div_line, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(div_line, ColorMake((SHADE_DIVIDER shr 16) and $FF,
    (SHADE_DIVIDER shr 8) and $FF, SHADE_DIVIDER and $FF), LV_STYLE_MAIN);

  { Signal Strength floor row }
  title := lv_label_create(shade_scroll);
  lv_label_set_text(title, 'Filter by Signal Strength');
  lv_obj_set_style_text_color(title, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  flr_row := FlexRow(shade_scroll, 6);
  lv_obj_set_size(flr_row, 448, 32);
  for rf := Low(TRssiFloor) to High(TRssiFloor) do
  begin
    floor_btns[rf] := lv_button_create(flr_row);
    FlexGrow(floor_btns[rf], 1);
    lv_obj_set_size(floor_btns[rf], 0, 32);
    lv_obj_set_style_pad_all(floor_btns[rf], 0, LV_STYLE_MAIN);
    lv_obj_add_event_cb(floor_btns[rf], @FloorBtnCb, LV_EVENT_CLICKED,
      pointer(PtrInt(Ord(rf))));
    btn_lbl := lv_label_create(floor_btns[rf]);
    case rf of
      rfOff: lv_label_set_text(btn_lbl, 'Off');
      rf50:  lv_label_set_text(btn_lbl, '-50 dBm');
      rf60:  lv_label_set_text(btn_lbl, '-60 dBm');
      rf70:  lv_label_set_text(btn_lbl, '-70 dBm');
    end;
    lv_obj_center(btn_lbl);
  end;
  StyleFloorBtns;

  { Divider 2 }
  div_line := lv_obj_create(shade_scroll);
  FlexStripStyle(div_line);
  lv_obj_set_size(div_line, 448, 1);
  lv_obj_set_style_bg_opa(div_line, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(div_line, ColorMake((SHADE_DIVIDER shr 16) and $FF,
    (SHADE_DIVIDER shr 8) and $FF, SHADE_DIVIDER and $FF), LV_STYLE_MAIN);

  { Two-way identity choice cards: Network Name OR MAC Address }
  title := lv_label_create(shade_scroll);
  lv_label_set_text(title, 'Filter by Network Name or MAC Address');
  lv_obj_set_style_text_color(title, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  mode_row := FlexRow(shade_scroll, 8);
  lv_obj_set_size(mode_row, 448, 48);

  card_ssid := FlexCol(mode_row, 2);
  FlexGrow(card_ssid, 1);
  FlexCenter(card_ssid);
  lv_obj_set_size(card_ssid, 0, 48);
  lv_obj_set_style_radius(card_ssid, 8, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(card_ssid, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_add_flag(card_ssid, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_event_cb(card_ssid, @ModeCardCb, LV_EVENT_CLICKED,
    pointer(PtrInt(Ord(fmSsid))));
  btn_lbl := lv_label_create(card_ssid);
  lv_label_set_text(btn_lbl, 'Network Name');
  lv_obj_set_style_text_color(btn_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(btn_lbl, LV_OBJ_FLAG_CLICKABLE);
  card_ssid_sub := lv_label_create(card_ssid);
  lv_label_set_text(card_ssid_sub, '0 selected');
  lv_obj_remove_flag(card_ssid_sub, LV_OBJ_FLAG_CLICKABLE);

  btn_lbl := lv_label_create(mode_row);
  lv_label_set_text(btn_lbl, 'OR');
  lv_obj_set_style_text_color(btn_lbl, ColorMake((TEXT_DIM shr 16) and $FF,
    (TEXT_DIM shr 8) and $FF, TEXT_DIM and $FF), LV_STYLE_MAIN);

  card_bssid := FlexCol(mode_row, 2);
  FlexGrow(card_bssid, 1);
  FlexCenter(card_bssid);
  lv_obj_set_size(card_bssid, 0, 48);
  lv_obj_set_style_radius(card_bssid, 8, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(card_bssid, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_add_flag(card_bssid, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_event_cb(card_bssid, @ModeCardCb, LV_EVENT_CLICKED,
    pointer(PtrInt(Ord(fmBssid))));
  btn_lbl := lv_label_create(card_bssid);
  lv_label_set_text(btn_lbl, 'MAC Address');
  lv_obj_set_style_text_color(btn_lbl, ColorMake($FF, $FF, $FF), LV_STYLE_MAIN);
  lv_obj_remove_flag(btn_lbl, LV_OBJ_FLAG_CLICKABLE);
  card_bssid_sub := lv_label_create(card_bssid);
  lv_label_set_text(card_bssid_sub, 'not in use');
  lv_obj_remove_flag(card_bssid_sub, LV_OBJ_FLAG_CLICKABLE);

  { Candidate list container (populated on open, cleaned on close) }
  shade_list := FlexCol(shade_scroll, 4);
  lv_obj_set_size(shade_list, 448, LV_SIZE_CONTENT);

  { 3) Fixed bottom drag handle bar (swipe-up close affordance, safe for corners) }
  handle_bar := FlexRow(quick_panel, 0);
  FlexCenter(handle_bar);
  lv_obj_set_size(handle_bar, SCREEN_W, 32);
  lv_obj_set_style_bg_opa(handle_bar, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(handle_bar, ColorMake((SHADE_HDR_BG shr 16) and $FF,
    (SHADE_HDR_BG shr 8) and $FF, SHADE_HDR_BG and $FF), LV_STYLE_MAIN);

  pill := lv_obj_create(handle_bar);
  FlexStripStyle(pill);
  lv_obj_set_size(pill, 72, 5);
  lv_obj_set_style_radius(pill, 3, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(pill, LV_OPA_COVER, LV_STYLE_MAIN);
  lv_obj_set_style_bg_color(pill, ColorMake($6E, $76, $81), LV_STYLE_MAIN);
  lv_obj_remove_flag(pill, LV_OBJ_FLAG_SCROLLABLE or LV_OBJ_FLAG_CLICKABLE);

  { ---- first paint + the revision-gated tick ---- }
  if not wa_touch_indicator_start(TBoardLvgl.Touch) then
    writeln('WA: W touch indicator unavailable');
  wa_gesture_attach(canvas_obj, @OnCanvasGesture);
  wa_gesture_set_shade(shade_scroll, SHADE_HANDLE_Y);
  BuildFake5GNets(fake_5g_nets);
  RefreshSnapshot;
  ApplySpanPreset(0);
  lv_timer_create(@TickCb, 15, nil);
end;

end.
