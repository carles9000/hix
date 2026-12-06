/*-----------------------------------------------------------
  File ......: hix_test_audit_h2.prg
  Author.....: Charly 9000
  Created....: 2026-11-27
  Description: Regression test for audit finding H2 — JWT accepted
               without exp claim (eternal tokens), with exp<=0, with
               non-numeric exp, and with far-future exp with no cap.

               Before fix: HIX_JwtValidate rejected only when exp>0
               and expired. Missing exp defaulted to 0 and silently
               skipped the check.

               Fix: exp must be present, numeric and >0. A new STATIC
               s_nJwtMaxExp (default 86400s = 24h) caps the exp-iat
               delta so leaked tokens cannot live for years. Setting
               max_exp=0 disables the cap for legacy tests.
  Usage      : ./app.exe --cli Audit/H02
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH2_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _TestExpMissing(      hCtx )
   _TestExpZeroOrNeg(    hCtx )
   _TestExpNonNumeric(   hCtx )
   _TestExpWithinMaxCap( hCtx )
   _TestExpBeyondMaxCap( hCtx )
   _TestSetupMaxExp(     hCtx )
   _TestConfigExposesMaxExp( hCtx )
   _TestMaxExpZeroDisablesCap( hCtx )

RETURN hCtx

STATIC PROCEDURE _TestExpMissing( hCtx )
   LOCAL cKey    := "h2-key"
   LOCAL nNow    := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL cToken, hPay

   // Forge a token with iss+iat but no exp. Before H2 fix this passed.
   cToken := HIX_JwtEncodeCustom( { "iss" => "HIX", "iat" => nNow }, cKey )
   hPay   := HIX_JwtValidate( cToken, cKey )

   HixTU_Check( hCtx, hPay == NIL, ;
      "H2.1 exp ausente -> NIL", ;
      "NIL", iif( hPay == NIL, "NIL", "H" ) )
RETURN

STATIC PROCEDURE _TestExpZeroOrNeg( hCtx )
   LOCAL cKey    := "h2-key"
   LOCAL nNow    := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL cZero, cNeg, hPay

   cZero := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => 0 }, cKey )
   hPay  := HIX_JwtValidate( cZero, cKey )

   HixTU_Check( hCtx, hPay == NIL, ;
      "H2.2a exp=0 -> NIL", ;
      "NIL", iif( hPay == NIL, "NIL", "H" ) )

   cNeg := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => -1 }, cKey )
   hPay := HIX_JwtValidate( cNeg, cKey )

   HixTU_Check( hCtx, hPay == NIL, ;
      "H2.2b exp<0 -> NIL", ;
      "NIL", iif( hPay == NIL, "NIL", "H" ) )
RETURN

STATIC PROCEDURE _TestExpNonNumeric( hCtx )
   LOCAL cKey := "h2-key"
   LOCAL nNow := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL cToken, hPay

   cToken := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => "forever" }, cKey )
   hPay   := HIX_JwtValidate( cToken, cKey )

   HixTU_Check( hCtx, hPay == NIL, ;
      "H2.3 exp no numerico -> NIL", ;
      "NIL", iif( hPay == NIL, "NIL", "H" ) )
RETURN

STATIC PROCEDURE _TestExpWithinMaxCap( hCtx )
   LOCAL cKey := "h2-key"
   LOCAL nNow := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL cToken, hPay

   // Default max_exp = 86400s (24h). A 1h token fits.
   cToken := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => nNow + 3600 }, cKey )
   hPay   := HIX_JwtValidate( cToken, cKey )

   HixTU_Check( hCtx, ValType( hPay ) == "H", ;
      "H2.4 exp dentro del cap default -> aceptado", ;
      "H", ValType( hPay ) )
RETURN

STATIC PROCEDURE _TestExpBeyondMaxCap( hCtx )
   LOCAL cKey := "h2-key"
   LOCAL nNow := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL cToken, hPay

   // Default max_exp = 86400s. A 10-year token must be rejected.
   cToken := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => nNow + 10 * 365 * 86400 }, cKey )
   hPay   := HIX_JwtValidate( cToken, cKey )

   HixTU_Check( hCtx, hPay == NIL, ;
      "H2.5 exp mas alla del cap -> NIL", ;
      "NIL", iif( hPay == NIL, "NIL", "H" ) )
RETURN

STATIC PROCEDURE _TestSetupMaxExp( hCtx )
   LOCAL nPrev := HIX_JwtMaxExp()

   HIX_MwJwtSetup( NIL, NIL, NIL, NIL, 7200 )

   HixTU_Check( hCtx, HIX_JwtMaxExp() == 7200, ;
      "H2.6 setup actualiza max_exp", ;
      "7200", hb_NToS( HIX_JwtMaxExp() ) )

   HIX_MwJwtSetup( NIL, NIL, NIL, NIL, nPrev )
RETURN

STATIC PROCEDURE _TestConfigExposesMaxExp( hCtx )
   LOCAL hCfg := HIX_MwJwtConfig()

   HixTU_Check( hCtx, hb_HHasKey( hCfg, "max_exp" ), ;
      "H2.7 HIX_MwJwtConfig incluye max_exp", ".T.", ;
      iif( hb_HHasKey( hCfg, "max_exp" ), ".T.", ".F." ) )

   HixTU_Check( hCtx, hCfg[ "max_exp" ] == 86400, ;
      "H2.7b max_exp default = 86400", ;
      "86400", hb_NToS( hCfg[ "max_exp" ] ) )
RETURN

STATIC PROCEDURE _TestMaxExpZeroDisablesCap( hCtx )
   LOCAL cKey  := "h2-key"
   LOCAL nNow  := Int( hb_TToSec( hb_DateTime() ) )
   LOCAL nPrev := HIX_JwtMaxExp()
   LOCAL cToken, hPay

   HIX_MwJwtSetup( NIL, NIL, NIL, NIL, 0 )

   cToken := HIX_JwtEncodeCustom( ;
      { "iss" => "HIX", "iat" => nNow, "exp" => nNow + 10 * 365 * 86400 }, cKey )
   hPay   := HIX_JwtValidate( cToken, cKey )

   HixTU_Check( hCtx, ValType( hPay ) == "H", ;
      "H2.8 max_exp=0 desactiva el cap", ;
      "H", ValType( hPay ) )

   HIX_MwJwtSetup( NIL, NIL, NIL, NIL, nPrev )
RETURN
