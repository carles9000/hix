/*-----------------------------------------------------------
  File ......: hix_test_audit_e14.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding E14 — "LongPollPush
               contador falso + JSON invalido":
                 1) nCount++ incluia subscribers que ya habian salido
                    del bus (timeout), inflando el numero reportado.
                 2) Un string no-JSON pasado en xData se concatenaba
                    tal cual en '{"data":<...>}', produciendo JSON roto.

               Fix v2.5.41:
                 - Nueva HIX_LpSerialize pura: string JSON valido pasa
                   literal; string no-JSON se re-encodea como string
                   JSON; resto via hb_jsonEncode; NIL -> "null".
                 - HIX_LongPollPush confirma via s_hBus que el mutex
                   sigue vivo antes de contar.

  Usage      : ./app.exe --cli Audit/E14
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditE14_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeE14( hCtx, "E14.ser.valid.json",   {|| _E14_SerValid(  hCtx ) } )
   _SafeE14( hCtx, "E14.ser.invalid.str",  {|| _E14_SerInv(    hCtx ) } )
   _SafeE14( hCtx, "E14.ser.hash",         {|| _E14_SerHash(   hCtx ) } )
   _SafeE14( hCtx, "E14.ser.array",        {|| _E14_SerArray(  hCtx ) } )
   _SafeE14( hCtx, "E14.ser.num",          {|| _E14_SerNum(    hCtx ) } )
   _SafeE14( hCtx, "E14.ser.bool",         {|| _E14_SerBool(   hCtx ) } )
   _SafeE14( hCtx, "E14.ser.nil",          {|| _E14_SerNil(    hCtx ) } )
   _SafeE14( hCtx, "E14.push.no.subs",     {|| _E14_NoSubs(    hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeE14( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC PROCEDURE _E14_SerValid( hCtx )
   LOCAL cRes := HIX_LpSerialize( '{"a":1}' )
   HixTU_Check( hCtx, cRes == '{"a":1}', ;
      "E14: JSON valido pasa literal", '{"a":1}', cRes )
RETURN

STATIC PROCEDURE _E14_SerInv( hCtx )
   LOCAL cRes := HIX_LpSerialize( "not-json!" )
   // hb_jsonEncode de un string lo envuelve en "..."
   HixTU_Check( hCtx, cRes == '"not-json!"', ;
      "E14: string invalido se envuelve en comillas", ;
      '"not-json!"', cRes )
RETURN

STATIC PROCEDURE _E14_SerHash( hCtx )
   LOCAL cRes, xTmp
   cRes := HIX_LpSerialize( { "k" => "v" } )
   // hb_jsonDecode confirma que es parseable
   HixTU_Check( hCtx, hb_jsonDecode( cRes, @xTmp ) > 0 .AND. ;
                      ValType( xTmp ) == "H" .AND. xTmp[ "k" ] == "v", ;
      "E14: hash -> JSON parseable", "hash parseable", cRes )
RETURN

STATIC PROCEDURE _E14_SerArray( hCtx )
   LOCAL cRes, xTmp
   cRes := HIX_LpSerialize( { 1, 2, 3 } )
   HixTU_Check( hCtx, hb_jsonDecode( cRes, @xTmp ) > 0 .AND. ;
                      ValType( xTmp ) == "A" .AND. Len( xTmp ) == 3, ;
      "E14: array -> JSON array", "[1,2,3]", cRes )
RETURN

STATIC PROCEDURE _E14_SerNum( hCtx )
   LOCAL cRes := HIX_LpSerialize( 42 )
   HixTU_Check( hCtx, cRes == "42", ;
      "E14: numero -> '42'", "42", cRes )
RETURN

STATIC PROCEDURE _E14_SerBool( hCtx )
   LOCAL cRes := HIX_LpSerialize( .T. )
   HixTU_Check( hCtx, cRes == "true", ;
      "E14: .T. -> 'true'", "true", cRes )
RETURN

STATIC PROCEDURE _E14_SerNil( hCtx )
   LOCAL cRes := HIX_LpSerialize( NIL )
   HixTU_Check( hCtx, cRes == "null", ;
      "E14: NIL -> 'null'", "null", cRes )
RETURN

STATIC PROCEDURE _E14_NoSubs( hCtx )
   // Push sobre canal sin subscribers: nCount debe ser 0 (antes seguia 0
   // tambien, pero esta aserción fija el contrato documentado tras E14)
   LOCAL nCount := HIX_LongPollPush( "e14_channel_no_subs", { "x" => 1 } )
   HixTU_Check( hCtx, nCount == 0, ;
      "E14: push sin subscribers -> count=0", 0, nCount )
RETURN
