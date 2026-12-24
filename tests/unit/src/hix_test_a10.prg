/*-----------------------------------------------------------
  File .......: hix_test_a10.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Unit test for security audit finding A-10 — SSE and
               long-poll channels are open by default.

               Root cause:
                 - hix_sse.prg:39-43  HIX_SseChannelAuthCheck returns
                   .T. when no callback is registered.
                 - hix_longpoll.prg:220-228 HIX_LpChannelAuthCheck
                   does the same.

               Both engines are fail-open: without a callback,
               ANY anonymous client can subscribe to ANY channel
               (predictable or not), triggering:
                 - Data leakage if channel names are guessable.
                 - Worker exhaustion with N long-poll connections.

               Invariantes (post-fix):
                 1) Sin callback registrado y sin opt-in explícito,
                    la auth debe devolver .F. (default-deny).
                 2) Con callback registrado, se respeta el valor
                    devuelto por el callback.
                 3) Opt-in explícito a canal público debe permitir
                    acceso anónimo cuando el operador lo decida.

               Bug actual: (1) devuelve .T. — fail-open.

  Usage      : ./app.exe --cli A10
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestA10_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeA10( hCtx, "A10.sse_default",      {|| _A10_SseDefault( hCtx )      } )
      _SafeA10( hCtx, "A10.sse_callback",     {|| _A10_SseCallback( hCtx )     } )
      _SafeA10( hCtx, "A10.lp_default",       {|| _A10_LpDefault( hCtx )       } )
      _SafeA10( hCtx, "A10.lp_callback",      {|| _A10_LpCallback( hCtx )      } )
      _SafeA10( hCtx, "A10.perip_reserve",    {|| _A10_PerIpReserve( hCtx )    } )
      _SafeA10( hCtx, "A10.perip_release",    {|| _A10_PerIpRelease( hCtx )    } )
      _SafeA10( hCtx, "A10.pertotal_cap",     {|| _A10_PerTotalCap( hCtx )     } )
      _SafeA10( hCtx, "A10.perip_zero_noop",  {|| _A10_PerIpZeroNoOp( hCtx )   } )
   FINALLY
      // Limpiar callbacks que hayamos instalado para no contaminar
      // otros tests del runner.
      HIX_SseChannelAuthSet( NIL )
      HIX_LpChannelAuthSet( NIL )
      HIX_RestConnResetForTest()

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeA10( hCtx, cTag, bTest )

   LOCAL oError, cDetail

   TRY
      Eval( bTest )
   CATCH oError
      cDetail := oError:description
      HixTU_Check( hCtx, .F., cTag + " threw: " + cDetail, "no throw", cDetail )
   END

RETURN


// ============================================================
// SSE sin callback — debería ser default-deny (post-fix).
// Bug actual: devuelve .T. para cualquier canal.
// ============================================================
STATIC PROCEDURE _A10_SseDefault( hCtx )

   LOCAL lCheck

   HIX_SseChannelAuthSet( NIL )   // asegurar estado limpio
   lCheck := HIX_SseChannelAuthCheck( NIL, "admin-private-channel" )

   HixTU_Check( hCtx, lCheck == .F., ;
      "A10: SSE sin callback debe denegar canal arbitrario", ".F.", ;
      iif( lCheck, ".T.", ".F." ) )

RETURN


// ============================================================
// SSE con callback — debe respetar el retorno del callback.
// Control: post-fix esta propiedad debe seguir funcionando.
// ============================================================
STATIC PROCEDURE _A10_SseCallback( hCtx )

   LOCAL lCheck

   HIX_SseChannelAuthSet( {|oReq, cCh| cCh == "public" } )

   lCheck := HIX_SseChannelAuthCheck( NIL, "public" )
   HixTU_Check( hCtx, lCheck == .T., ;
      "A10: SSE con callback — canal permitido (control)", ".T.", ;
      iif( lCheck, ".T.", ".F." ) )

   lCheck := HIX_SseChannelAuthCheck( NIL, "secret" )
   HixTU_Check( hCtx, lCheck == .F., ;
      "A10: SSE con callback — canal denegado (control)", ".F.", ;
      iif( lCheck, ".T.", ".F." ) )

   HIX_SseChannelAuthSet( NIL )

RETURN


// ============================================================
// LongPoll sin callback — mismo bug que SSE.
// ============================================================
STATIC PROCEDURE _A10_LpDefault( hCtx )

   LOCAL lCheck

   HIX_LpChannelAuthSet( NIL )
   lCheck := HIX_LpChannelAuthCheck( NIL, "admin-private-channel" )

   HixTU_Check( hCtx, lCheck == .F., ;
      "A10: LongPoll sin callback debe denegar canal arbitrario", ".F.", ;
      iif( lCheck, ".T.", ".F." ) )

RETURN


// ============================================================
// LongPoll con callback — debe respetar el retorno.
// ============================================================
STATIC PROCEDURE _A10_LpCallback( hCtx )

   LOCAL lCheck

   HIX_LpChannelAuthSet( {|oReq, cCh| cCh == "public" } )

   lCheck := HIX_LpChannelAuthCheck( NIL, "public" )
   HixTU_Check( hCtx, lCheck == .T., ;
      "A10: LongPoll con callback — canal permitido (control)", ".T.", ;
      iif( lCheck, ".T.", ".F." ) )

   lCheck := HIX_LpChannelAuthCheck( NIL, "secret" )
   HixTU_Check( hCtx, lCheck == .F., ;
      "A10: LongPoll con callback — canal denegado (control)", ".F.", ;
      iif( lCheck, ".T.", ".F." ) )

   HIX_LpChannelAuthSet( NIL )

RETURN


// ============================================================
// [2a pasada A-10] Limites DoS SSE/long-poll por IP.
// Antes del fix, pool_rest no tenia contadores per-IP:
// un cliente abusivo podia abrir N streams con la misma IP y
// saturar los workers (misma superficie que WS/B6).
// ============================================================
STATIC PROCEDURE _A10_PerIpReserve( hCtx )

   LOCAL cIP := "10.0.0.42"
   LOCAL n

   HIX_RestConnResetForTest()

   // Primera reserva por debajo del cap: aceptada.
   HixTU_Check( hCtx, HIX_RestConnReserve( cIP, 100, 3 ) == .T., ;
      "A10: perip reserve 1/3 acepta", ".T.", "?" )

   // Llevar el contador a 3 (dos reservas mas) y la cuarta rechaza.
   HIX_RestConnReserve( cIP, 100, 3 )
   HIX_RestConnReserve( cIP, 100, 3 )
   HixTU_Check( hCtx, HIX_RestConnReserve( cIP, 100, 3 ) == .F., ;
      "A10: perip reserve 4/3 rechaza", ".F.", "?" )

   // Otra IP no se ve afectada.
   HixTU_Check( hCtx, HIX_RestConnReserve( "10.0.0.99", 100, 3 ) == .T., ;
      "A10: otra IP no afectada por cap de la primera", ".T.", "?" )

   n := HIX_RestConnActiveForIp( cIP )
   HixTU_Check( hCtx, n == 3, ;
      "A10: contador perip tras saturar = 3", "3", hb_NToS( n ) )

   HIX_RestConnResetForTest()

RETURN


STATIC PROCEDURE _A10_PerIpRelease( hCtx )

   LOCAL cIP := "10.0.0.42"

   HIX_RestConnResetForTest()

   HIX_RestConnReserve( cIP, 100, 2 )
   HIX_RestConnReserve( cIP, 100, 2 )

   // Con cap=2 lleno, la tercera rechaza
   HixTU_Check( hCtx, HIX_RestConnReserve( cIP, 100, 2 ) == .F., ;
      "A10: release — cap lleno antes de release", ".F.", "?" )

   // Tras liberar uno, reserve vuelve a aceptar
   HIX_RestConnRelease( cIP )
   HixTU_Check( hCtx, HIX_RestConnReserve( cIP, 100, 2 ) == .T., ;
      "A10: release — tras liberar, acepta de nuevo", ".T.", "?" )

   // Hash se limpia cuando el contador de esa IP cae a 0
   HIX_RestConnRelease( cIP )
   HIX_RestConnRelease( cIP )
   HixTU_Check( hCtx, HIX_RestConnActiveForIp( cIP ) == 0, ;
      "A10: contador perip en 0 tras liberar todas", "0", ;
      hb_NToS( HIX_RestConnActiveForIp( cIP ) ) )

   HIX_RestConnResetForTest()

RETURN


STATIC PROCEDURE _A10_PerTotalCap( hCtx )

   HIX_RestConnResetForTest()

   HIX_RestConnReserve( "1.1.1.1", 2, 100 )
   HIX_RestConnReserve( "2.2.2.2", 2, 100 )

   // Cap total=2, aunque la IP tenga headroom
   HixTU_Check( hCtx, HIX_RestConnReserve( "3.3.3.3", 2, 100 ) == .F., ;
      "A10: cap total rechaza aunque perip tenga headroom", ".F.", "?" )

   HIX_RestConnResetForTest()

RETURN


STATIC PROCEDURE _A10_PerIpZeroNoOp( hCtx )

   LOCAL i, lAll := .T.

   HIX_RestConnResetForTest()

   // 0 en ambos límites = sin tope (compat con instalaciones que
   // quieran desactivar el gate).
   FOR i := 1 TO 20
      IF ! HIX_RestConnReserve( "10.0.0.1", 0, 0 )
         lAll := .F.
         EXIT
      ENDIF
   NEXT

   HixTU_Check( hCtx, lAll, ;
      "A10: limites a 0 = sin tope (20 reservas ok)", ".T.", ;
      iif( lAll, ".T.", ".F." ) )

   HIX_RestConnResetForTest()

RETURN
