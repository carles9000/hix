/*-----------------------------------------------------------
  File ......: hix_test_audit_b2.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding B2 (v2.5.13):

               Antes del fix, el PING keepalive se enviaba con payload
               vacio y cualquier frame recibido (TEXT, BINARY, PONG
               unsolicited, incluso un PONG sin PING previo) reseteaba
               `nIdle` + `lPingSent`. Un peer zombi que spameaba TEXT
               cada 500 ms pero no respondia a ningun PING quedaba
               enmascarado como "vivo" indefinidamente — detectar la
               caida del canal backward requeria un timeout TCP del SO
               (minutos, no segundos).

               Fix v2.5.13 (RFC 6455 §5.5.2 + §5.5.3):
                 - THixWsConn gana `cPingNonce` (4 bytes) y
                   `nPingDeadline` (hb_MilliSeconds). Se setean al
                   emitir PING y solo se limpian al recibir PONG con
                   `cPayload == cPingNonce`.
                 - Nueva funcion HIX_WsRandomPingNonce() → 4 bytes
                   aleatorios via hb_randomInt. No es criptografico
                   (no es un secreto) — solo un marcador de identidad
                   para el PONG matching.
                 - Nueva funcion HIX_WsMatchAndClearPong( oConn, cPayload )
                   devuelve .T. y limpia el estado si cPayload matchea
                   el nonce activo; .F. en caso contrario sin tocar
                   nada. Permite testear el contrato sin loop completo.
                 - El loop ya NO resetea nIdle/lPingSent al recibir
                   frames arbitrarios. Solo el CASE WS_OP_PONG con
                   matching exitoso cuenta como liveness.
                 - Check wall-clock del deadline al inicio de cada
                   vuelta — belt+suspenders del `nIdle > nPingTimeout`.

  Usage      : ./app.exe --cli Audit/B02
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

// ============================================================
// Mock IO — duck-type Write/Read. No se usa Read en B2; Write solo
// para satisfacer _HixWSSendPing si algun test lo invocara.
// ============================================================
CLASS THixB2MockIO

   DATA lWriteOk     INIT .T.
   DATA cLastWritten INIT ""

   METHOD New()
   METHOD Write( cData, nTimeout )
   METHOD Close()

ENDCLASS

METHOD New() CLASS THixB2MockIO
RETURN Self

METHOD Write( cData, nTimeout ) CLASS THixB2MockIO
   HB_SYMBOL_UNUSED( nTimeout )
   ::cLastWritten := cData
RETURN ::lWriteOk

METHOD Close() CLASS THixB2MockIO
RETURN Self

// ============================================================
// Suite
// ============================================================
FUNCTION HIX_TestAuditB2_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   _SafeB2( hCtx, "B2.nonce.len",    {|| _B2_NonceLength(     hCtx ) } )
   _SafeB2( hCtx, "B2.nonce.random", {|| _B2_NonceDistinct(   hCtx ) } )
   _SafeB2( hCtx, "B2.conn.default", {|| _B2_ConnDefaults(    hCtx ) } )
   _SafeB2( hCtx, "B2.match.empty",  {|| _B2_MatchNoNonce(    hCtx ) } )
   _SafeB2( hCtx, "B2.match.wrong",  {|| _B2_MatchWrongNonce( hCtx ) } )
   _SafeB2( hCtx, "B2.match.ok",     {|| _B2_MatchOk(         hCtx ) } )
   _SafeB2( hCtx, "B2.match.replay", {|| _B2_NoReplay(        hCtx ) } )
   _SafeB2( hCtx, "B2.match.nil",    {|| _B2_MatchNilGuard(   hCtx ) } )

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeB2( hCtx, cTag, bTest )
   LOCAL oErr
   TRY
      Eval( bTest )
   CATCH oErr
      HixTU_Check( hCtx, .F., ;
         cTag + " exception: " + hb_defaultValue( oErr:description, "?" ) + ;
         " @" + hb_defaultValue( oErr:operation, "?" ), ;
         "sin excepcion", "EXC" )
   END
RETURN

// ============================================================
// Nonce: longitud exacta 4 bytes
// ============================================================
STATIC PROCEDURE _B2_NonceLength( hCtx )

   LOCAL c := HIX_WsRandomPingNonce()

   HixTU_Check( hCtx, HB_ISSTRING( c ), ;
      "B2.1 nonce es string", ".T.", HB_ISSTRING( c ) )
   HixTU_Check( hCtx, Len( c ) == 4, ;
      "B2.1 nonce longitud == 4 bytes", 4, Len( c ) )

RETURN

// ============================================================
// Nonce: dos llamadas consecutivas raramente coinciden (1/2^32)
// ============================================================
STATIC PROCEDURE _B2_NonceDistinct( hCtx )

   LOCAL c1  := HIX_WsRandomPingNonce()
   LOCAL c2  := HIX_WsRandomPingNonce()
   LOCAL c3  := HIX_WsRandomPingNonce()
   LOCAL c4  := HIX_WsRandomPingNonce()
   LOCAL c5  := HIX_WsRandomPingNonce()
   LOCAL nUniq
   LOCAL aAll := { c1, c2, c3, c4, c5 }

   // Contamos unicos — 5 llamadas con nonce de 32 bits tendrian
   // probabilidad de colision ~ 0 (~1/2^30 por par, 10 pares aqui).
   nUniq := _CountUnique( aAll )

   HixTU_Check( hCtx, nUniq >= 4, ;
      "B2.2 nonces 5 llamadas >= 4 distintos (prob colision ~ 0)", ">=4", nUniq )

RETURN

STATIC FUNCTION _CountUnique( aAll )
   LOCAL h := { => }
   LOCAL c
   FOR EACH c IN aAll
      h[ c ] := .T.
   NEXT
RETURN Len( h )

// ============================================================
// Conn: defaults cPingNonce="" y nPingDeadline=0 recien construida
// ============================================================
STATIC PROCEDURE _B2_ConnDefaults( hCtx )

   LOCAL oConn := THixWsConn():New( THixB2MockIO():New(), "127.0.0.1" )

   HixTU_Check( hCtx, oConn:cPingNonce == "", ;
      "B2.3 conn default cPingNonce == ''", "", oConn:cPingNonce )
   HixTU_Check( hCtx, oConn:nPingDeadline == 0, ;
      "B2.3 conn default nPingDeadline == 0", 0, oConn:nPingDeadline )

RETURN

// ============================================================
// Match: sin PING en vuelo (cPingNonce=="") cualquier PONG se rechaza
// ============================================================
STATIC PROCEDURE _B2_MatchNoNonce( hCtx )

   LOCAL oConn := THixWsConn():New( THixB2MockIO():New(), "127.0.0.1" )
   LOCAL lRet

   oConn:cPingNonce    := ""
   oConn:nPingDeadline := 0

   lRet := HIX_WsMatchAndClearPong( oConn, "AAAA" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B2.4 PONG sin PING previo rechazado", .F., lRet )

RETURN

// ============================================================
// Match: PONG con nonce erroneo devuelve .F. y NO limpia el estado
// ============================================================
STATIC PROCEDURE _B2_MatchWrongNonce( hCtx )

   LOCAL oConn := THixWsConn():New( THixB2MockIO():New(), "127.0.0.1" )
   LOCAL lRet

   oConn:cPingNonce    := "ABCD"
   oConn:nPingDeadline := hb_MilliSeconds() + 10000

   lRet := HIX_WsMatchAndClearPong( oConn, "XXXX" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B2.5 PONG nonce erroneo devuelve .F.", .F., lRet )
   HixTU_Check( hCtx, oConn:cPingNonce == "ABCD", ;
      "B2.5 PONG erroneo NO limpia cPingNonce", "ABCD", oConn:cPingNonce )
   HixTU_Check( hCtx, oConn:nPingDeadline > 0, ;
      "B2.5 PONG erroneo NO limpia nPingDeadline", ">0", oConn:nPingDeadline )

RETURN

// ============================================================
// Match: PONG con nonce correcto devuelve .T. y limpia estado
// ============================================================
STATIC PROCEDURE _B2_MatchOk( hCtx )

   LOCAL oConn := THixWsConn():New( THixB2MockIO():New(), "127.0.0.1" )
   LOCAL cNonce := HIX_WsRandomPingNonce()
   LOCAL lRet

   oConn:cPingNonce    := cNonce
   oConn:nPingDeadline := hb_MilliSeconds() + 10000

   lRet := HIX_WsMatchAndClearPong( oConn, cNonce )

   HixTU_Check( hCtx, lRet == .T., ;
      "B2.6 PONG matching devuelve .T.", .T., lRet )
   HixTU_Check( hCtx, oConn:cPingNonce == "", ;
      "B2.6 PONG matching limpia cPingNonce", "", oConn:cPingNonce )
   HixTU_Check( hCtx, oConn:nPingDeadline == 0, ;
      "B2.6 PONG matching limpia nPingDeadline", 0, oConn:nPingDeadline )

RETURN

// ============================================================
// Match: tras un match correcto, un segundo PONG con el mismo nonce
// (replay) es rechazado — el estado ya quedo limpio.
// ============================================================
STATIC PROCEDURE _B2_NoReplay( hCtx )

   LOCAL oConn := THixWsConn():New( THixB2MockIO():New(), "127.0.0.1" )
   LOCAL cNonce := HIX_WsRandomPingNonce()
   LOCAL lFirst, lReplay

   oConn:cPingNonce    := cNonce
   oConn:nPingDeadline := hb_MilliSeconds() + 10000

   lFirst  := HIX_WsMatchAndClearPong( oConn, cNonce )
   lReplay := HIX_WsMatchAndClearPong( oConn, cNonce )

   HixTU_Check( hCtx, lFirst == .T., ;
      "B2.7 primer PONG matching OK", .T., lFirst )
   HixTU_Check( hCtx, lReplay == .F., ;
      "B2.7 replay del mismo PONG rechazado", .F., lReplay )

RETURN

// ============================================================
// Match: oConn == NIL devuelve .F. sin excepcion (defensa)
// ============================================================
STATIC PROCEDURE _B2_MatchNilGuard( hCtx )

   LOCAL lRet := HIX_WsMatchAndClearPong( NIL, "anything" )

   HixTU_Check( hCtx, lRet == .F., ;
      "B2.8 oConn NIL devuelve .F. sin excepcion", .F., lRet )

RETURN
