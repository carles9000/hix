/*-----------------------------------------------------------
  File ......: hix_test_audit_d8.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding D8 — tras 504,
               socket reutilizado mientras handler sigue vivo.

               Patron antes del fix:
                 En el worker HTTP (DO WHILE lKeepAlive), si el
                 dispatcher lanza 504:
                 1) HIX_ShowError escribe la respuesta 504.
                 2) oReq:lKeepAlive sigue .T. (Connection: keep-alive
                    del request original), el worker iteraba.
                 3) Hijo zombie (hb_threadDetach) seguia ejecutando
                    user code con referencia a oIO.
                 4) Nuevo request del cliente -> MISMO socket.
                 5) Si el zombie escribe directo a oIO (UWriteChunk,
                    HIX_EchoAdd flusheado), los bytes se interleavan
                    en medio del request siguiente.

                 D7 cerro Respond()/RespondStart() via mutex, pero
                 no las escrituras directas a oIO.

               Fix v2.5.21:
                 En _HixExecWithTimeout, antes de HIX_Throw(504):
                   IF oReq != NIL
                      oReq:lKeepAlive := .F.
                   ENDIF
                 El worker lee oReq:lKeepAlive al final del request
                 (linea 267) y sale del bucle -> oIO:Close(). Cliente
                 abre socket nuevo; zombie ya no puede interleavar.

  Usage      : ./app.exe --cli Audit/D8
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD8_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD8( hCtx, "D8.timeout.forces.close.keepalive", {|| _D8_TimeoutForcesClose( hCtx ) } )
      _SafeD8( hCtx, "D8.clean.exit.preserves.keepalive", {|| _D8_CleanPreservesKA(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD8( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// D8.timeout.forces.close.keepalive — dispatcher con nExecTimeout=300
// sobre .prg con hb_idleSleep(5). Captura 504 y verifica que el oReq
// quedo con lKeepAlive=.F. para que el worker salga del bucle.
STATIC PROCEDURE _D8_TimeoutForcesClose( hCtx )

   LOCAL oDisp, hCfg, oCfgSave, oReq, oErr
   LOCAL cTmpDir, cPrgPath
   LOCAL lGot504

   cTmpDir   := hb_DirTemp() + "hix_tm_d8" + hb_ps()
   cPrgPath  := cTmpDir + "d8_hang.prg"

   IF ! hb_DirExists( cTmpDir ) ; hb_DirCreate( cTmpDir ) ; ENDIF

   hb_MemoWrit( cPrgPath, ;
      "FUNCTION Main()" + hb_eol() + ;
      "   hb_idleSleep( 5 )" + hb_eol() + ;
      "RETURN ''" + hb_eol() )

   HIX_LoadConfig()
   oCfgSave := hb_HClone( HIX_GetConfig() )
   hCfg     := HIX_GetConfig()
   hCfg[ "app" ][ "env" ]  := "dev"
   hCfg[ "paths"    ][ "root" ] := hb_StrShrink( cTmpDir, 1 )

   oDisp              := THixDispatcher():New( hb_StrShrink( cTmpDir, 1 ) )
   oDisp:nExecTimeout := 300

   oReq := TMockRequest():New( "/d8_hang.prg", "GET" )
   oReq:lKeepAlive := .T.   // simula request Connection: keep-alive

   lGot504 := .F.
   oErr    := NIL

   TRY
      oDisp:Dispatch( oReq )
   CATCH oErr
      lGot504 := ( ValType( oErr ) == "O" .AND. oErr:subCode == 504 )
   END

   HixTU_Check( hCtx, lGot504, ;
      "D8: dispatcher lanza 504 por timeout", ;
      ".T.", ;
      iif( lGot504, ".T.", hb_CStr( iif( ValType( oErr ) == "O", oErr:subCode, "no-error" ) ) ) )

   HixTU_Check( hCtx, oReq:lKeepAlive == .F., ;
      "D8: tras 504, oReq:lKeepAlive forzado a .F.", ;
      ".F.", hb_ValToExp( oReq:lKeepAlive ) )

   HIX_SetConfig( oCfgSave )
   IF hb_FileExists( cPrgPath ) ; hb_FileDelete( cPrgPath ) ; ENDIF
   IF hb_DirExists( hb_StrShrink( cTmpDir, 1 ) ) ; HIX_SafeDirDelete( hb_StrShrink( cTmpDir, 1 ) ) ; ENDIF

RETURN


// D8.clean.exit.preserves.keepalive — guard negativo: un dispatch
// normal (sin timeout) NO toca lKeepAlive. Asegura que el fix solo
// se activa en el camino 504, no en el camino limpio.
STATIC PROCEDURE _D8_CleanPreservesKA( hCtx )

   LOCAL oDisp, hCfg, oCfgSave, oReq, oErr
   LOCAL cTmpDir, cPrgPath

   cTmpDir   := hb_DirTemp() + "hix_tm_d8b" + hb_ps()
   cPrgPath  := cTmpDir + "d8_clean.prg"

   IF ! hb_DirExists( cTmpDir ) ; hb_DirCreate( cTmpDir ) ; ENDIF

   hb_MemoWrit( cPrgPath, ;
      "FUNCTION Main()" + hb_eol() + ;
      "RETURN 'ok'" + hb_eol() )

   HIX_LoadConfig()
   oCfgSave := hb_HClone( HIX_GetConfig() )
   hCfg     := HIX_GetConfig()
   hCfg[ "app" ][ "env" ]  := "dev"
   hCfg[ "paths"    ][ "root" ] := hb_StrShrink( cTmpDir, 1 )

   oDisp              := THixDispatcher():New( hb_StrShrink( cTmpDir, 1 ) )
   oDisp:nExecTimeout := 5000   // holgado

   oReq := TMockRequest():New( "/d8_clean.prg", "GET" )
   oReq:lKeepAlive := .T.

   oErr := NIL

   TRY
      oDisp:Dispatch( oReq )
   CATCH oErr
   END

   HixTU_Check( hCtx, oErr == NIL, ;
      "D8: dispatch limpio no lanza error", ;
      "NIL", iif( oErr == NIL, "NIL", oErr:description ) )

   HixTU_Check( hCtx, oReq:lKeepAlive == .T., ;
      "D8: dispatch limpio preserva lKeepAlive=.T.", ;
      ".T.", hb_ValToExp( oReq:lKeepAlive ) )

   HIX_SetConfig( oCfgSave )
   IF hb_FileExists( cPrgPath ) ; hb_FileDelete( cPrgPath ) ; ENDIF
   IF hb_DirExists( hb_StrShrink( cTmpDir, 1 ) ) ; HIX_SafeDirDelete( hb_StrShrink( cTmpDir, 1 ) ) ; ENDIF

RETURN
