{ c_bq27220 - app-side L1 binding for the espressif__bq27220 fuel gauge
  driver (the esp-units.pas submodule is used frozen: business bindings
  live in this project, the submodule's L1 grammar is followed - cdecl;
  external, C names kept).

  The handle is whatever the board's BMGR battery device hands out (a
  void * in the driver, bq27220.h:122); which board uses which gauge is
  boardgauge's knowledge, never this unit's. Register map, I2C address
  and cell profile stay inside the vendor driver.

  Driver fact (bq27220.c:71-77): the uint16_t getters have no error
  return - an I2C failure reads back as 0. }

unit c_bq27220;

{$mode objfpc}{$H+}

interface

uses
  c_bmgr;  { cuint16 / cint16 scalar aliases }

type
  { typedef void *bq27220_handle_t; - bq27220.h:122 }
  bq27220_handle_t = pointer;

{ uint16_t bq27220_get_voltage(bq27220_handle_t handle); - bq27220.h:221 }
function bq27220_get_voltage(handle: bq27220_handle_t): cuint16; cdecl; external;
{ int16_t bq27220_get_current(bq27220_handle_t handle); - bq27220.h:230 }
function bq27220_get_current(handle: bq27220_handle_t): cint16; cdecl; external;
{ uint16_t bq27220_get_state_of_charge(bq27220_handle_t handle); - bq27220.h:317 }
function bq27220_get_state_of_charge(handle: bq27220_handle_t): cuint16; cdecl; external;

implementation

end.
