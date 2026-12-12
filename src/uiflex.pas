{ uiflex - pure Pascal LVGL 9.6 flex layout bindings & semantic helpers.
  No C wrapper functions in wifi_cfg_shim.c; only a compile-time
  _Static_assert in wifi_cfg_shim.c guards the enum constants below
  against LVGL header drift across upgrades (DESIGN.md 4.2, 10 G). }

unit uiflex;

{$mode objfpc}{$H+}

interface

uses
  c_bmgr,
  c_lvgl;

const
  { lv_layout.h }
  LV_LAYOUT_FLEX = 1;

  { lv_flex.h: lv_flex_align_t }
  LV_FLEX_ALIGN_START         = 0;
  LV_FLEX_ALIGN_END           = 1;
  LV_FLEX_ALIGN_CENTER        = 2;
  LV_FLEX_ALIGN_SPACE_EVENLY  = 3;
  LV_FLEX_ALIGN_SPACE_AROUND  = 4;
  LV_FLEX_ALIGN_SPACE_BETWEEN = 5;

  { lv_flex.h: lv_flex_flow_t }
  LV_FLEX_FLOW_ROW         = $00;
  LV_FLEX_FLOW_COLUMN      = $01;
  LV_FLEX_FLOW_ROW_WRAP    = $04;
  LV_FLEX_FLOW_COLUMN_WRAP = $05;

  { lv_area.h: LV_SIZE_CONTENT = (1 << 29) | ((1 << 29) - 1) }
  LV_SIZE_CONTENT = $3FFFFFFF;

  { lv_color.h: lv_opa_t }
  LV_OPA_TRANSP = 0;
  LV_OPA_COVER  = 255;

{ Direct LVGL 9.6 linkable symbols (verified via nm on liblvgl__lvgl.a) }
procedure lv_obj_set_layout(obj: plv_obj_t; layout: cuint); cdecl; external;
procedure lv_obj_set_flex_flow(obj: plv_obj_t; flow: cint); cdecl; external;
procedure lv_obj_set_flex_align(obj: plv_obj_t;
  main_place, cross_place, track_cross_place: cint); cdecl; external;
procedure lv_obj_set_flex_grow(obj: plv_obj_t; grow: Byte); cdecl; external;
procedure lv_obj_set_style_pad_all(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_pad_hor(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_pad_ver(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_pad_row(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_pad_column(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_pad_gap(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_border_width(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_border_color(obj: plv_obj_t; value: cuint;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_radius(obj: plv_obj_t; value: cint32;
  selector: cuint); cdecl; external;
procedure lv_obj_set_style_bg_opa(obj: plv_obj_t; value: Byte;
  selector: cuint); cdecl; external;
function lv_pct(x: cint32): cint32; cdecl; external;

{ Semantic flex helpers (~5 helpers per DESIGN.md 4.2):
  Strip default theme padding/border/radius so row height & spacing stay exact. }
procedure FlexStripStyle(obj: plv_obj_t);
function FlexRow(parent: plv_obj_t; gap_px: cint32;
  scrollable: boolean = False): plv_obj_t;
function FlexCol(parent: plv_obj_t; gap_px: cint32;
  scrollable: boolean = False): plv_obj_t;
procedure FlexGrow(obj: plv_obj_t; weight: Byte = 1);
procedure FlexSpaceBetween(obj: plv_obj_t;
  cross_align: cint = LV_FLEX_ALIGN_CENTER);
procedure FlexCenter(obj: plv_obj_t);

implementation

procedure FlexStripStyle(obj: plv_obj_t);
begin
  lv_obj_set_style_pad_all(obj, 0, LV_STYLE_MAIN);
  lv_obj_set_style_border_width(obj, 0, LV_STYLE_MAIN);
  lv_obj_set_style_radius(obj, 0, LV_STYLE_MAIN);
  lv_obj_set_style_bg_opa(obj, LV_OPA_TRANSP, LV_STYLE_MAIN);
end;

function FlexRow(parent: plv_obj_t; gap_px: cint32;
  scrollable: boolean): plv_obj_t;
begin
  Result := lv_obj_create(parent);
  FlexStripStyle(Result);
  if not scrollable then
    lv_obj_remove_flag(Result, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_layout(Result, LV_LAYOUT_FLEX);
  lv_obj_set_flex_flow(Result, LV_FLEX_FLOW_ROW);
  lv_obj_set_flex_align(Result, LV_FLEX_ALIGN_START,
    LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
  lv_obj_set_style_pad_column(Result, gap_px, LV_STYLE_MAIN);
end;

function FlexCol(parent: plv_obj_t; gap_px: cint32;
  scrollable: boolean): plv_obj_t;
begin
  Result := lv_obj_create(parent);
  FlexStripStyle(Result);
  if not scrollable then
    lv_obj_remove_flag(Result, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_layout(Result, LV_LAYOUT_FLEX);
  lv_obj_set_flex_flow(Result, LV_FLEX_FLOW_COLUMN);
  lv_obj_set_flex_align(Result, LV_FLEX_ALIGN_START,
    LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START);
  lv_obj_set_style_pad_row(Result, gap_px, LV_STYLE_MAIN);
end;

procedure FlexGrow(obj: plv_obj_t; weight: Byte);
begin
  lv_obj_set_flex_grow(obj, weight);
end;

procedure FlexSpaceBetween(obj: plv_obj_t; cross_align: cint);
begin
  lv_obj_set_flex_align(obj, LV_FLEX_ALIGN_SPACE_BETWEEN,
    cross_align, cross_align);
end;

procedure FlexCenter(obj: plv_obj_t);
begin
  lv_obj_set_flex_align(obj, LV_FLEX_ALIGN_CENTER,
    LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
end;

end.
