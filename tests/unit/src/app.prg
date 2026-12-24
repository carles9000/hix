/*-----------------------------------------------------------
  File ......: app.prg
  Author.....: Charly 9000
  Created....: 2026-06-03
  Modified...: 2026-06-05
  Description: HIX Test Master — web dashboard de tests
  Usage      : go.bat -> http://localhost:8099
 -----------------------------------------------------------*/
#INCLUDE "hbclass.ch"
#INCLUDE "fileio.ch"
#INCLUDE "hix_const.ch"
#INCLUDE "hix_logger.ch"
#INCLUDE "hbsocket.ch"

STATIC s_lRunning   := .F.
STATIC s_mtxRun     := NIL
STATIC s_cLogFile   := ""
STATIC s_cTestsLog  := ""
STATIC s_oPeer      := NIL
STATIC s_nPeerPort  := 8100
STATIC s_aActivity  := {}
STATIC s_mtxAct     := NIL
STATIC s_nActSeq    := 0
STATIC s_nTLogCount := 0
STATIC s_nTLogMax   := 1500

#ifndef __PLATFORM__WINDOWS
   REQUEST CURL_VERSION
   REQUEST HPDF_VERSION_TEXT
#endif

FUNCTION Main( ... )

   LOCAL oServer
   LOCAL cSep
   LOCAL cArg := iif( PCount() > 0, hb_PValue( 1 ), "" )

   // ErrorBlock no-interactivo para el runner. El default
   // de Harbour llama Alert() ante errores RDD/DBCMD y bloquea esperando
   // teclado — bajo CI (stdin cerrado) pasa, pero con stdin abierto deja
   // la suite colgada (reproducido en A0209 "Alias already in use").
   // Con Break(e) el error sube a los TRY/CATCH de _RunCli/_RunWebTest.
   ErrorBlock( {|oErr| Break( oErr ) } )

   s_mtxRun    := hb_mutexCreate()
   s_mtxAct    := hb_mutexCreate()

   // Tests operan a menudo en hb_DirTemp() (fuera de HIX_AppRoot()).
   // Registrar para que HIX_Safe* acepte los borrados legítimos de
   // los propios tests. La blacklist de sistema sigue vigente:
   // hb_DirTemp() no puede resolver a c:\windows aunque intente.
   HIX_SafeRegisterDir( hb_DirTemp() )

   // traces\ es el directorio unico de diagnostico de los tests: trazas
   // (_TLog), log del runner y logs que generan los propios tests. Si no
   // existe, hb_vfOpen() falla en silencio y se pierde todo el diagnostico.
   IF ! hb_vfDirExists( hb_DirBase() + "traces" )
      hb_vfDirMake( hb_DirBase() + "traces" )
   ENDIF

   s_cLogFile  := hb_DirBase() + "traces" + hb_ps() + "hix.log"
   s_cTestsLog := hb_DirBase() + "traces" + hb_ps() + "tests_run.log"
   hb_FileDelete( s_cLogFile )
   hb_FileDelete( s_cTestsLog )
   hb_FileDelete( hb_DirBase() + "traces" + hb_ps() + "info.txt" )
   hb_FileDelete( hb_DirBase() + "traces" + hb_ps() + "console.txt" )
   hb_FileDelete( hb_DirBase() + "traces" + hb_ps() + "activity.log" )
   cSep := "=== RUN " + DToS( Date() ) + " " + Time() + " ===" + hb_eol()
   hb_MemoWrit( s_cTestsLog, cSep )

   // Headless CLI mode: run all tests and exit

   IF cArg == "--cli"

      _RunCli( iif( PCount() > 1, hb_PValue( 2 ), "" ) )
      RETURN NIL

   ENDIF

   s_oPeer := _PeerStart( s_nPeerPort )

   // Instalar hook de lifecycle: cada Start/Stop de cualquier THixServer
   // (principal + sub-servers de los tests) emite una nota de actividad.
   HIX_SetLifecycleHook( {| cState, cLabel | HixTM_Note( cLabel, cState ) } )

   oServer := THixServer():New()

   oServer:AddRouteGet( "index",     "/",             "index.html"         )
   oServer:AddRouteGet( "api_tests",   "/api/tests",    {|| RouteApiTests()   } )
   oServer:AddRouteGet( "api_run",    "/api/run",      {|| RouteApiRun()     } )
   oServer:AddRouteGet( "api_log",    "/api/log",      {|| RouteApiLog()     } )
   oServer:AddRouteGet( "api_testlog", "/api/testlog",  {|| RouteApiTestLog() } )
   oServer:AddRouteGet( "api_sse",    "/api/test-sse", {|| RouteTestSSE()    } )
   oServer:AddRouteGet( "api_reset",  "/api/reset",    {|| RouteApiReset()   } )
   oServer:AddRouteGet( "api_activity", "/api/activity", {|| RouteApiActivity() } )
   oServer:AddRoutePost( "api_tracedump", "/api/tracedump", {|| RouteApiTraceDump() } )
   oServer:AddRouteGet( "api_info",    "/api/info",     {|| RouteApiInfo()    } )
   // Verificacion asistida — ejecuta un solo test y devuelve el hCtx.
   oServer:AddRouteGet( "api_test_one", "/api/test/one",   {|| RouteApiTestOne()   } )
   oServer:AddRouteGet( "api_test_audit", "/api/test/audit/:id", {|| RouteApiTestAudit() } )

   oServer:Start( .F. )

   DO WHILE oServer:lRunning

      IF Inkey( 0.5 ) == 27

         EXIT

      ENDIF

   ENDDO

   oServer:Stop()

RETURN NIL

// -------------------------------------------------------
// CLI mode: run all tests, print summary, set ErrorLevel
// -------------------------------------------------------
STATIC PROCEDURE _RunCli( cFilter )

   LOCAL aGroups := _TestGroups()
   LOCAL aGroup, aTest, hCtx, oErr
   LOCAL nTotal := 0, nPass := 0, nFail := 0
   LOCAL nRun := 0
   LOCAL cStatus, cKey, cFilterUp
   LOCAL lAll

   hb_default( @cFilter, "" )
   lAll      := Empty( cFilter ) .OR. cFilter == "*"
   cFilterUp := Upper( cFilter )

   HIX_LoggerInit( s_cLogFile, HIX_LOG_INFO, .T. )
   HIX_MetricsInit()

   OutStd( "HIX Test Master — CLI mode" + iif( lAll, "", " [filter=" + cFilter + "]" ) + hb_eol() )
   OutStd( Replicate( "-", 50 ) + hb_eol() )

   FOR EACH aGroup IN aGroups

      FOR EACH aTest IN aGroup[ 2 ]

         cKey := aGroup[ 1 ] + "/" + aTest[ 1 ]

         IF ! lAll .AND. ! ( cFilterUp $ Upper( cKey ) )
            LOOP
         ENDIF

         nRun++
         OutStd( "  " + cKey + " ... " )
         hCtx := NIL

         TRY

            hCtx := Eval( aTest[ 2 ] )
         CATCH oErr
            OutStd( "[EXCEPTION] " + oErr:description + hb_eol() )
            hCtx := _ErrorCtx( oErr:description )

         END

         IF hCtx != NIL

            nTotal += hCtx[ "total" ]
            nPass  += hCtx[ "passed" ]
            nFail  += hCtx[ "failed" ]
            cStatus := iif( hCtx[ "failed" ] == 0, "ok", "FAIL (" + hb_ntos( hCtx[ "failed" ] ) + ")" )
         ELSE
            cStatus := "ERROR"
            nFail++

         ENDIF

         OutStd( cStatus + hb_eol() )

         // Temporary — dump failing assertions per test in CLI mode
         IF hCtx != NIL .AND. hCtx[ "failed" ] > 0
            AEval( hCtx[ "results" ], {| hRes | ;
               iif( hRes[ "status" ] == "pass", NIL, ;
                    OutStd( "     [FAIL] " + hRes[ "name" ] + " -- " + hb_ValToStr( hRes[ "msg" ] ) + hb_eol() ) ) } )
         ENDIF

      NEXT

   NEXT

   IF ! lAll .AND. nRun == 0
      OutStd( Replicate( "-", 50 ) + hb_eol() )
      OutStd( "No tests matched filter: " + cFilter + hb_eol() )
      OutStd( "End test..." + hb_eol() )
      ErrorLevel( 2 )
      RETURN
   ENDIF

   OutStd( Replicate( "-", 50 ) + hb_eol() )
   OutStd( hb_ntos( nTotal ) + " total | " + hb_ntos( nPass ) + " passed | " + hb_ntos( nFail ) + " failed" + hb_eol() )
   OutStd( "End test..." + hb_eol() )

   ErrorLevel( iif( nFail == 0, 0, 1 ) )

RETURN

// -------------------------------------------------------
// GET /api/tests
// -------------------------------------------------------
FUNCTION RouteApiTests()

   LOCAL aGroups := _TestGroups()
   LOCAL aResult := {}
   LOCAL hGroup, aGroup, aTest

   FOR EACH aGroup IN aGroups

      hGroup := { "name" => aGroup[ 1 ], "tests" => {} }

      FOR EACH aTest IN aGroup[ 2 ]

         AAdd( hGroup[ "tests" ], { "name" => aTest[ 1 ], "exists" => .T. } )

      NEXT

      AAdd( aResult, hGroup )

   NEXT

   USendJson( aResult )

RETURN NIL

// -------------------------------------------------------
// GET /api/run?group=all|Core|...   (SSE stream)
// -------------------------------------------------------
FUNCTION RouteApiRun()

   LOCAL cGroup  := UGet( "group", "all" )
   LOCAL aGroups := _TestGroups()
   LOCAL aToRun  := {}
   LOCAL aGroup, aTest, hCtx, oErr
   LOCAL hEvent, hRes, cLine, cOut
   LOCAL oSavedReq, oSavedCtx, hSavedRoutes
   LOCAL nT0, nLap

   hb_mutexLock( s_mtxRun )

   IF s_lRunning

      hb_mutexUnlock( s_mtxRun )
      _TLog( "RouteApiRun 409 - s_lRunning busy" )
      USendError( 409, "Run already in progress" )
      RETURN NIL

   ENDIF

   s_lRunning := .T.
   hb_mutexUnlock( s_mtxRun )

   HixTM_ActivityReset()

   FOR EACH aGroup IN aGroups

      IF cGroup == "all" .OR. Lower( cGroup ) == Lower( aGroup[ 1 ] )

         FOR EACH aTest IN aGroup[ 2 ]

            AAdd( aToRun, { aGroup[ 1 ], aTest[ 1 ], aTest[ 2 ] } )

         NEXT

      ENDIF

   NEXT

   _TLog( "RouteApiRun start group=" + cGroup + " count=" + hb_ntos( Len( aToRun ) ) )

   TRY

      IF Empty( aToRun )

         USendError( 404, "Group not found: " + cGroup )
      ELSE

         USendStreamStart( "text/event-stream", 200, { ;
            "Cache-Control"     => "no-cache", ;
            "X-Accel-Buffering" => "no"        ;
            } )

         _SseEvent( { "type" => "init", "count" => Len( aToRun ) } )

         FOR EACH aTest IN aToRun

            IF ! HIX_ServerIsRunning()

               _TLog( "RouteApiRun ABORT — server stopping" )
               EXIT

            ENDIF

            _SseEvent( { "type" => "running", "group" => aTest[ 1 ], "test" => aTest[ 2 ] } )

            oSavedReq    := HIX_GetRequest()
            oSavedCtx    := HIX_GetContext()
            hSavedRoutes := HIX_RoutesSnapshot()
            hCtx := NIL
            HIX_EchoClear()
            _TLog( "Eval " + aTest[ 1 ] + "/" + aTest[ 2 ] + " [echo=" + hb_ntos( Len( oSavedReq:cEchoBuffer ) ) + " lResp=" + hb_ValToStr( oSavedReq:lResponded ) + "]" )

            nT0 := hb_MilliSeconds()

            TRY

               hCtx := Eval( aTest[ 3 ] )
            CATCH oErr
               _TLog( "Test " + aTest[ 2 ] + " exception: " + oErr:description )
               hCtx := _ErrorCtx( oErr:description )

            END

            nLap := Int( hb_MilliSeconds() - nT0 )

            HIX_EchoClear()
            _TLog( "Eval done " + aTest[ 2 ] + " [echo=" + hb_ntos( Len( oSavedReq:cEchoBuffer ) ) + " lResp=" + hb_ValToStr( oSavedReq:lResponded ) + "]" )
            // Restore thread-local request/context and router state
            HIX_SetRequest( oSavedReq )
            HIX_SetContext( oSavedCtx )
            HIX_RoutesRestore( hSavedRoutes )
            // Restore global logger/metrics that tests may have closed
            HIX_LoggerInit( s_cLogFile, HIX_LOG_INFO, .T. )
            HIX_MetricsInit()

            IF hCtx == NIL

               hCtx := _ErrorCtx( "Run() returned NIL" )

            ENDIF

            FOR EACH hRes IN hCtx[ "results" ]

               cLine := iif( hRes[ "status" ] == "pass", "[PASS] ", "[FAIL] " ) + hRes[ "name" ]
               IF hb_HHasKey( hRes, "ms" )
                  cLine += " (" + hb_NToS( hRes[ "ms" ] ) + "ms)"
               ENDIF
               _SseEvent( { "type" => "line", "test" => aTest[ 2 ], "line" => cLine } )

               IF ! Empty( hRes[ "msg" ] )

                  _SseEvent( { "type" => "line", "test" => aTest[ 2 ], "line" => "       " + hRes[ "msg" ] } )

               ENDIF

            NEXT

            cOut   := _HCtxToOutput( hCtx, aTest[ 2 ] )
            hb_MemoWrit( s_cTestsLog, hb_MemoRead( s_cTestsLog ) + "[" + aTest[ 1 ] + "] " + cOut + hb_eol() )
            hEvent := { ;
               "type"   => "result",                                                          ;
               "group"  => aTest[ 1 ],                                                          ;
               "test"   => aTest[ 2 ],                                                          ;
               "status" => iif( hCtx[ "failed" ] > 0 .OR. hCtx[ "total" ] == 0, "fail", "ok" ), ;
               "total"  => hCtx[ "total" ],                                                     ;
               "passed" => hCtx[ "passed" ],                                                    ;
               "failed" => hCtx[ "failed" ],                                                    ;
               "ms"     => nLap,                                                                ;
               "output" => cOut                                                               ;
               }
            _SseEvent( hEvent )

         NEXT

         _SseEvent( { "type" => "done" } )
         USendStreamEnd()

      ENDIF

   CATCH oErr
      _TLog( "RouteApiRun outer exception: " + oErr:description )

      FINALLY
      hb_mutexLock( s_mtxRun )
      s_lRunning := .F.
      hb_mutexUnlock( s_mtxRun )
      _TLog( "RouteApiRun end - s_lRunning released" )

   END

RETURN NIL

// -------------------------------------------------------
// GET /api/log?from=N — lineas del hix.log desde cursor N
// Returns: { file, total, lines[] }
// -------------------------------------------------------
FUNCTION RouteApiLog()

   LOCAL cLog, aLines, nFrom, nTotal, aResult, i

   nFrom  := Val( UGet( "from", "0" ) )
   cLog   := hb_MemoRead( s_cLogFile )
   aLines := hb_ATokens( StrTran( cLog, Chr( 13 ), "" ), Chr( 10 ) )
   // Trim trailing empty lines
   nTotal := Len( aLines )

   DO WHILE nTotal > 0 .AND. Empty( AllTrim( aLines[ nTotal ] ) )

      nTotal--

   ENDDO

   // If cursor is beyond current total (e.g. log was reset), restart from 0

   IF nFrom > nTotal ; nFrom := 0 ; ENDIF

   aResult := {}

   FOR i := nFrom + 1 TO nTotal

      AAdd( aResult, aLines[ i ] )

   NEXT

   USendJson( { "file" => s_cLogFile, "total" => nTotal, "lines" => aResult } )

RETURN NIL

// -------------------------------------------------------
// GET /api/testlog?from=N — lineas del tests_run.log desde cursor N
// -------------------------------------------------------
FUNCTION RouteApiTestLog()

   LOCAL cLog, aLines, nFrom, nTotal, aResult, i

   nFrom  := Val( UGet( "from", "0" ) )
   cLog   := hb_MemoRead( s_cTestsLog )
   aLines := hb_ATokens( StrTran( cLog, Chr( 13 ), "" ), Chr( 10 ) )
   nTotal := Len( aLines )

   DO WHILE nTotal > 0 .AND. Empty( AllTrim( aLines[ nTotal ] ) )

      nTotal--

   ENDDO

   IF nFrom > nTotal ; nFrom := 0 ; ENDIF

   aResult := {}

   FOR i := nFrom + 1 TO nTotal

      AAdd( aResult, aLines[ i ] )

   NEXT

   USendJson( { "file" => s_cTestsLog, "total" => nTotal, "lines" => aResult } )

RETURN NIL

// -------------------------------------------------------
// GET /api/info — info del binario (compilador, OS, Harbour)
// -------------------------------------------------------
FUNCTION RouteApiInfo()

   USendJson( { ;
      "compiler" => hb_Compiler(), ;
      "os"       => OS(),          ;
      "harbour"  => Version(),     ;
      "version"  => HIX_Version() + HIX_SubVersion() ;
      } )

RETURN NIL

// -------------------------------------------------------
// GET /api/test/one?name=<TestName>
// Ejecuta un único test síncrono y devuelve el hCtx en JSON.
// Uso: para Verificacion asistida via curl.
// -------------------------------------------------------
FUNCTION RouteApiTestOne()

   LOCAL cName := UGet( "name", "" )
   LOCAL aGroup, aTest, bBlock := NIL
   LOCAL hCtx, oErr, oSavedReq

   IF Empty( cName )
      USendJson( { "error" => "missing 'name' query param" }, 400 )
      RETURN NIL
   ENDIF

   FOR EACH aGroup IN _TestGroups()
      FOR EACH aTest IN aGroup[ 2 ]
         IF Lower( aTest[ 1 ] ) == Lower( cName )
            bBlock := aTest[ 2 ]
            EXIT
         ENDIF
      NEXT
      IF bBlock != NIL ; EXIT ; ENDIF
   NEXT

   IF bBlock == NIL
      USendJson( { "error" => "test '" + cName + "' not found" }, 404 )
      RETURN NIL
   ENDIF

   // Los tests internos pueden invocar HIX_RouteDispatch() con TMockRequest,
   // lo que pisa el thread-local del request activo. Guardamos y restauramos.
   oSavedReq := HIX_GetRequest()

   TRY
      hCtx := Eval( bBlock )
   CATCH oErr
      HIX_SetRequest( oSavedReq )
      USendJson( { "error" => "exception: " + oErr:description }, 500 )
      RETURN NIL
   END

   HIX_SetRequest( oSavedReq )
   USendJson( hCtx )

RETURN NIL

// -------------------------------------------------------
// GET /api/test/audit/:id  →  mapea id (p.ej. "a0101") a
// HIX_TestAudit_A0101_Run() y devuelve hCtx JSON.
// -------------------------------------------------------
FUNCTION RouteApiTestAudit()

   LOCAL cId := Lower( UParam( "id", "" ) )
   LOCAL cFn, hCtx, oErr, oSavedReq

   IF Empty( cId )
      USendJson( { "error" => "missing id" }, 400 )
      RETURN NIL
   ENDIF

   cFn := "HIX_TestAudit_" + Upper( cId ) + "_Run"

   // Los tests de auditoría usan TMockRequest → HIX_RouteDispatch(), lo que
   // reemplaza el thread-local del request. Sin restaurar, USendJson(hCtx)
   // escribiría al mock y el cliente HTTP recibe "Empty reply from server".
   oSavedReq := HIX_GetRequest()

   TRY
      hCtx := hb_ExecFromArray( cFn, {} )
   CATCH oErr
      HIX_SetRequest( oSavedReq )
      USendJson( { "error" => "audit test '" + cFn + "' failed or not linked: " + oErr:description }, 500 )
      RETURN NIL
   END

   HIX_SetRequest( oSavedReq )

   IF hCtx == NIL .OR. ValType( hCtx ) != "H"
      USendJson( { "error" => "audit test '" + cFn + "' returned non-hash" }, 500 )
      RETURN NIL
   ENDIF

   USendJson( hCtx )

RETURN NIL

// -------------------------------------------------------
// GET /api/reset — libera s_lRunning si un run quedo colgado
// -------------------------------------------------------
FUNCTION RouteApiReset()

   hb_mutexLock( s_mtxRun )
   s_lRunning := .F.
   hb_mutexUnlock( s_mtxRun )
   USendJson( { "ok" => .T. } )

RETURN NIL

// -------------------------------------------------------
// GET /api/test-sse — diagnostico SSE (5 pings 500ms)
// -------------------------------------------------------
FUNCTION RouteTestSSE()

   LOCAL i

   USendStreamStart( "text/event-stream", 200, { ;
      "Cache-Control"     => "no-cache", ;
      "X-Accel-Buffering" => "no"        ;
      } )

   FOR i := 1 TO 5

      hb_idleSleep( 0.5 )
      _SseEvent( { "type" => "ping", "i" => i } )

   NEXT

   _SseEvent( { "type" => "done" } )
   USendStreamEnd()

RETURN NIL

// -------------------------------------------------------
// Helpers internos
// -------------------------------------------------------
STATIC FUNCTION _ErrorCtx( cMsg )
RETURN { "total" => 1, "passed" => 0, "failed" => 1, ;
      "results" => { { "status" => "fail", "name" => "ERROR", "msg" => cMsg } } }

STATIC FUNCTION _Pending()
RETURN { "total" => 1, "passed" => 0, "failed" => 1, ;
      "results" => { { "status" => "fail", "name" => "Pendiente de implementar", "msg" => "" } } }

STATIC FUNCTION _HCtxToOutput( hCtx, cName )

   LOCAL cOut := "--- " + cName + " ---" + hb_eol()
   LOCAL hRes

   FOR EACH hRes IN hCtx[ "results" ]

      cOut += iif( hRes[ "status" ] == "pass", "[PASS] ", "[FAIL] " ) + hRes[ "name" ]
      IF hb_HHasKey( hRes, "ms" )
         cOut += " (" + hb_NToS( hRes[ "ms" ] ) + "ms)"
      ENDIF
      cOut += hb_eol()

      IF ! Empty( hRes[ "msg" ] )

         cOut += "       " + hRes[ "msg" ] + hb_eol()
      ELSEIF hRes[ "status" ] == "pass" .AND. ! Empty( hb_HGetDef( hRes, "exp", "" ) )
         cOut += "       Expected: " + hRes[ "exp" ] + "  Got: " + hRes[ "got" ] + hb_eol()

      ENDIF

   NEXT

   cOut += hb_eol() + hb_ntos( hCtx[ "total" ] ) + " total | " + ;
      hb_ntos( hCtx[ "passed" ] ) + " passed | " + ;
      hb_ntos( hCtx[ "failed" ] ) + " failed" + hb_eol()

RETURN cOut

STATIC PROCEDURE _SseEvent( hData )

   USendChunk( "data: " + hb_jsonEncode( hData ) + Chr( 10 ) + Chr( 10 ) )

RETURN

// Encola una "nota" de actividad. Se persiste en un fichero para
// que el UI la lea via poll HTTP simple (/api/activity), sin depender
// de streams SSE que puedan bloquearse con el lifecycle de mini-servers.
// cLabel: texto corto para el badge (ej. "Server On", "Waiting...")
// cKind : "start" | "on" | "stop" | "off" | "wait" | "info" (por defecto "info")
FUNCTION HixTM_Note( cLabel, cKind )

   LOCAL nSeq, cLine, cFile, lOk, oErr

   hb_default( @cLabel, "" )
   hb_default( @cKind,  "info" )

   IF s_mtxAct == NIL

      _TLog( "HixTM_Note SKIP (mtx=NIL) label=" + cLabel + " kind=" + cKind )
      RETURN NIL

   ENDIF

   hb_mutexLock( s_mtxAct )
   s_nActSeq++
   nSeq := s_nActSeq
   AAdd( s_aActivity, { nSeq, hb_MilliSeconds(), cLabel, cKind } )

   DO WHILE Len( s_aActivity ) > 200

      hb_ADel( s_aActivity, 1, .T. )

   ENDDO

   hb_mutexUnlock( s_mtxAct )

   // Persistir en fichero (append line) — el UI hace poll de esto.
   cFile := _ActFilePath()
   cLine := hb_ntos( nSeq ) + Chr( 9 ) + hb_CStr( cKind ) + Chr( 9 ) + hb_CStr( cLabel ) + hb_eol()
   lOk := .F.

   TRY

      hb_MemoWrit( cFile, iif( hb_FileExists( cFile ), hb_MemoRead( cFile ), "" ) + cLine )
      lOk := .T.
   CATCH oErr
      _TLog( "HixTM_Note WRITE FAIL seq=" + hb_ntos( nSeq ) + " err=" + oErr:description )

   END

   _TLog( "HixTM_Note seq=" + hb_ntos( nSeq ) + " kind=" + cKind + " label=" + cLabel + ;
      " file=" + iif( lOk, "OK", "FAIL" ) + " queue=" + hb_ntos( Len( s_aActivity ) ) )

RETURN NIL

STATIC FUNCTION _ActFilePath()
RETURN hb_DirBase() + "traces" + hb_ps() + "activity.log"

// GET /api/activity?from=N — poll simple. Devuelve JSON con notas > from.
FUNCTION RouteApiActivity()

   LOCAL nFrom := Val( UGet( "from", "0" ) )
   LOCAL aRes := {}, aLines, cLine, aParts, nSeq
   LOCAL lExists := hb_FileExists( _ActFilePath() )
   LOCAL nFileSize := iif( lExists, hb_FSize( _ActFilePath() ), - 1 )

   IF lExists

      aLines := hb_ATokens( StrTran( hb_MemoRead( _ActFilePath() ), Chr( 13 ), "" ), Chr( 10 ) )

      FOR EACH cLine IN aLines

         IF Empty( cLine ) ; LOOP ; ENDIF

         aParts := hb_ATokens( cLine, Chr( 9 ) )

         IF Len( aParts ) < 3 ; LOOP ; ENDIF

         nSeq := Val( aParts[ 1 ] )

         IF nSeq > nFrom

            AAdd( aRes, { "seq" => nSeq, "kind" => aParts[ 2 ], "label" => aParts[ 3 ] } )

         ENDIF

      NEXT

   ENDIF

   _TLog( "RouteApiActivity from=" + hb_ntos( nFrom ) + " last=" + hb_ntos( s_nActSeq ) + ;
      " notes=" + hb_ntos( Len( aRes ) ) + " fileExists=" + iif( lExists, "T", "F" ) + ;
      " size=" + hb_ntos( nFileSize ) )

   USendJson( { "notes" => aRes, "last" => s_nActSeq } )

RETURN NIL

// Vaciar el log de actividad al arrancar un run nuevo.
FUNCTION HixTM_ActivityReset()

   LOCAL lExisted := hb_FileExists( _ActFilePath() )
   LOCAL lDeleted := .F.

   IF s_mtxAct != NIL ; hb_mutexLock( s_mtxAct ) ; ENDIF

   s_aActivity := {}
   s_nActSeq   := 0

   IF s_mtxAct != NIL ; hb_mutexUnlock( s_mtxAct ) ; ENDIF

   IF lExisted

      lDeleted := hb_FileDelete( _ActFilePath() )

   ENDIF

   // Reset trazas: reactivar TLog y limpiar ficheros de diagnostico.
   s_nTLogCount := 0
   hb_FileDelete( hb_DirBase() + "traces" + hb_ps() + "info.txt" )
   hb_FileDelete( hb_DirBase() + "traces" + hb_ps() + "console.txt" )
   _TLog( "HixTM_ActivityReset existed=" + iif( lExisted, "T", "F" ) + ;
      " deleted=" + iif( lDeleted, "T", "F" ) + " path=" + _ActFilePath() )

RETURN NIL

STATIC PROCEDURE _TLog( cMsg )

   LOCAL nH

   IF s_nTLogCount >= s_nTLogMax

      RETURN

   ENDIF

   s_nTLogCount++
   nH := hb_vfOpen( hb_DirBase() + "traces" + hb_ps() + "info.txt", hb_bitOr( FO_WRITE, FO_CREAT ) )

   IF nH != NIL

      hb_vfSeek( nH, 0, FS_END )
      hb_vfWrite( nH, "[App] " + hb_ntos( hb_MilliSeconds() ) + " " + cMsg + hb_eol() )

      IF s_nTLogCount == s_nTLogMax

         hb_vfWrite( nH, "[App] --- TLog CAP REACHED (" + hb_ntos( s_nTLogMax ) + " lines) ---" + hb_eol() )

      ENDIF

      hb_vfClose( nH )

   ENDIF

RETURN

// POST /api/tracedump — el navegador vuelca su console.log aqui.
// Sirve para leer las trazas del cliente sin depender
// del DevTools que va rodando en pantalla.
FUNCTION RouteApiTraceDump()

   LOCAL cBody := UBody()
   LOCAL cFile := hb_DirBase() + "traces" + hb_ps() + "console.txt"

   IF Empty( cBody )

      USendJson( { "ok" => .F., "empty" => .T. } )
      RETURN NIL

   ENDIF

   TRY

      hb_MemoWrit( cFile, iif( hb_FileExists( cFile ), hb_MemoRead( cFile ), "" ) + cBody )
   CATCH

   END

   USendJson( { "ok" => .T., "bytes" => Len( cBody ) } )

RETURN NIL

// -------------------------------------------------------
// Peer server (port 8100) — HTTP/1.0 raw TCP, sin THixServer.
// No toca config global, logger ni metrics del servidor principal.
// Arranca en hilo propio; muere con el proceso.
// -------------------------------------------------------

FUNCTION HIX_TestPeer_Port()
RETURN s_nPeerPort

// Public entry point: guarantees the peer server is running (idempotent).
// Needed by tests that run in --cli mode, where Main() does not
// reach the _PeerStart line before delegating to _RunCli.
FUNCTION HIX_TestPeer_Ensure()
   IF s_oPeer == NIL
      s_oPeer := _PeerStart( s_nPeerPort )
      hb_idleSleep( 0.1 )   // give the listen thread a beat
   ENDIF
RETURN s_oPeer

STATIC FUNCTION _PeerStart( nPort )

   LOCAL oSock

   oSock := hb_socketOpen()

   IF oSock == NIL

      _TLog( "Peer: socket open failed" )
      RETURN NIL

   ENDIF

   hb_socketSetReuseAddr( oSock, .T. )

   IF ! hb_socketBind( oSock, { HB_SOCKET_AF_INET, "0.0.0.0", nPort } )

      _TLog( "Peer: bind port " + hb_ntos( nPort ) + " failed" )
      hb_socketClose( oSock )
      RETURN NIL

   ENDIF

   IF ! hb_socketListen( oSock, 16 )

      _TLog( "Peer: listen failed" )
      hb_socketClose( oSock )
      RETURN NIL

   ENDIF

   _TLog( "Peer listening on :" + hb_ntos( nPort ) )

RETURN hb_threadStart( {|| _PeerAcceptLoop( oSock ) } )

STATIC PROCEDURE _PeerAcceptLoop( oSock )

   LOCAL oClient, aAddr

   DO WHILE .T.

      oClient := hb_socketAccept( oSock, @aAddr, 500 )

      IF ! Empty( oClient )

         hb_threadStart( {|| _PeerServe( oClient ) } )

      ENDIF

   ENDDO

RETURN

STATIC PROCEDURE _PeerServe( oSock )

   LOCAL cBuf    := Space( 16384 )
   LOCAL nRead, cLine, cMethod, cPath, cQuery, cBody, cResp, nStatus, nMs, nQ, nSp
   LOCAL cCrLf   := Chr( 13 ) + Chr( 10 )
   LOCAL cHeadersRaw, cReqBody, hHeaders, nSep, nCL, nExtra, cExtra

   nRead := hb_socketRecv( oSock, @cBuf, 16384, 0, 3000 )

   IF nRead <= 0 ; hb_socketClose( oSock ) ; RETURN ; ENDIF

   cBuf := Left( cBuf, nRead )

   // "GET /path?q=v HTTP/1.0"
   cLine   := Left( cBuf, At( Chr( 13 ), cBuf ) - 1 )
   nSp     := At( " ", cLine )
   cMethod := Left( cLine, nSp - 1 )
   cPath   := AllTrim( SubStr( cLine, nSp + 1 ) )
   nSp     := At( " ", cPath )

   IF nSp > 0 ; cPath := Left( cPath, nSp - 1 ) ; ENDIF

   nQ := At( "?", cPath )

   IF nQ > 0

      cQuery := SubStr( cPath, nQ + 1 )
      cPath  := Left( cPath, nQ - 1 )
   ELSE
      cQuery := ""

   ENDIF

   // Split headers / body
   nSep     := At( cCrLf + cCrLf, cBuf )
   IF nSep > 0
      cHeadersRaw := Left( cBuf, nSep - 1 )
      cReqBody    := SubStr( cBuf, nSep + 4 )
   ELSE
      cHeadersRaw := cBuf
      cReqBody    := ""
   ENDIF

   hHeaders := _PParseHeaders( cHeadersRaw )

   // If Content-Length says more than what we have, pull the rest
   IF hb_HHasKey( hHeaders, "content-length" )
      nCL    := Val( hHeaders[ "content-length" ] )
      nExtra := nCL - Len( cReqBody )
      DO WHILE nExtra > 0
         cExtra := Space( nExtra )
         nRead  := hb_socketRecv( oSock, @cExtra, nExtra, 0, 3000 )
         IF nRead <= 0 ; EXIT ; ENDIF
         cReqBody += Left( cExtra, nRead )
         nExtra   -= nRead
      ENDDO
   ENDIF

   nStatus := 200

   DO CASE

      CASE cPath == "/ping"
         cBody := hb_jsonEncode( { "ok" => .T., "port" => s_nPeerPort } )
      CASE cPath == "/echo"
         cBody := hb_jsonEncode( { ;
            "method"  => cMethod, ;
            "path"    => cPath,   ;
            "query"   => cQuery,  ;
            "headers" => hHeaders, ;
            "body"    => cReqBody } )
      CASE cPath == "/slow"
         nMs := Val( _PQParam( cQuery, "ms", "100" ) )

      IF nMs < 0 ; nMs := 0 ; ENDIF ; IF nMs > 5000 ; nMs := 5000 ; ENDIF

         hb_idleSleep( nMs / 1000 )
         cBody := hb_jsonEncode( { "waited" => nMs } )
      CASE Left( cPath, 8 ) == "/status/"
         nStatus := Val( SubStr( cPath, 9 ) )
         IF nStatus < 100 .OR. nStatus > 599 ; nStatus := 200 ; ENDIF
         cBody := hb_jsonEncode( { "status" => nStatus, "path" => cPath } )
      CASE Left( cPath, 6 ) == "/file/"
         // Serve N bytes of deterministic content: 'X' repeated N times.
         // Clamped at 1 MiB to protect the test peer.
         nMs := Val( SubStr( cPath, 7 ) )
         IF nMs < 0        ; nMs := 0        ; ENDIF
         IF nMs > 1048576  ; nMs := 1048576  ; ENDIF
         cBody := Replicate( "X", nMs )
         // Skip default JSON headers below by short-circuiting: build
         // response inline with content-type octet-stream.
         cResp  := "HTTP/1.0 " + hb_ntos( nStatus ) + " OK"  + cCrLf
         cResp  += "Content-Type: application/octet-stream"    + cCrLf
         cResp  += "Content-Length: " + hb_ntos( Len( cBody ) ) + cCrLf
         cResp  += "Connection: close" + cCrLf + cCrLf
         cResp  += cBody
         hb_socketSend( oSock, cResp, Len( cResp ), 0, 3000 )
         hb_socketClose( oSock )
         RETURN
      CASE cPath == "/upload"
         // Accept any verb, return size + first 16 + last 16 bytes so
         // tests can verify byte-for-byte transport.
         cBody := hb_jsonEncode( { ;
            "method" => cMethod, ;
            "size"   => Len( cReqBody ), ;
            "first"  => Left( cReqBody, 16 ), ;
            "last"   => Right( cReqBody, 16 ) } )
      OTHERWISE
         nStatus := 404
         cBody   := hb_jsonEncode( { "error" => "not found" } )

   ENDCASE

   cResp  := "HTTP/1.0 " + hb_ntos( nStatus ) + " OK"  + cCrLf
   cResp  += "Content-Type: application/json"            + cCrLf
   cResp  += "Content-Length: " + hb_ntos( Len( cBody ) ) + cCrLf
   cResp  += "Connection: close" + cCrLf + cCrLf
   cResp  += cBody

   hb_socketSend( oSock, cResp, Len( cResp ), 0, 3000 )
   hb_socketClose( oSock )

RETURN

STATIC FUNCTION _PParseHeaders( cRaw )

   LOCAL hRet := { => }
   LOCAL aLines, cLine, nCol, i

   HB_HCaseMatch( hRet, .F. )

   aLines := hb_ATokens( cRaw, Chr( 13 ) + Chr( 10 ) )
   FOR i := 2 TO Len( aLines )   // skip request-line
      cLine := aLines[ i ]
      IF Empty( cLine ) ; LOOP ; ENDIF
      nCol := At( ":", cLine )
      IF nCol > 0
         hRet[ Lower( AllTrim( Left( cLine, nCol - 1 ) ) ) ] := ;
            AllTrim( SubStr( cLine, nCol + 1 ) )
      ENDIF
   NEXT

RETURN hRet

STATIC FUNCTION _PQParam( cQuery, cKey, cDef )

   LOCAL aPairs, cPair, nEq

   hb_default( @cDef, "" )

   IF Empty( cQuery ) ; RETURN cDef ; ENDIF

   aPairs := hb_ATokens( cQuery, "&" )

   FOR EACH cPair IN aPairs

      nEq := At( "=", cPair )

      IF nEq > 0 .AND. Left( cPair, nEq - 1 ) == cKey

         RETURN SubStr( cPair, nEq + 1 )

      ENDIF

   NEXT

RETURN cDef

// -------------------------------------------------------
// Grupos de tests — codeblocks directos (in-process)
// -------------------------------------------------------
STATIC FUNCTION _TestGroups()
RETURN { ;
      { "Core", { ;
      { "Server",       {|| HIX_TestServer_Run()       } }, ;
      { "Core",         {|| HIX_TestCore_Run()         } }, ;
      { "Pool",         {|| HIX_TestPool_Run()         } }, ;
      { "PoolHix",      {|| HIX_TestPoolHix_Run()      } }, ;
      { "DataPool",     {|| HIX_TestDataPool_Run()     } }, ;
      { "NewOverrides", {|| HIX_TestNewOverrides_Run() } }  ;
      } }, ;
      { "Routing", { ;
      { "Router",        {|| HIX_TestRouter_Run()        } }, ;
      { "RouteStream",   {|| HIX_TestRouteStream_Run()   } }, ;
      { "Dispatcher",    {|| HIX_TestDispatcher_Run()    } }, ;
      { "Helpers",       {|| HIX_TestHelpers_Run()       } }, ;
      { "Request",       {|| HIX_TestRequest_Run()       } }, ;
      { "HttpFraming",   {|| HIX_TestHttpFraming_Run()   } }, ;
      { "OptionalParam", {|| HIX_TestOptionalParam_Run() } }, ;
      { "Context",       {|| HIX_TestContext_Run()       } }, ;
      { "Resource",      {|| HIX_TestResource_Run()      } }, ;
      { "LoadRoutes",    {|| HIX_TestLoadRoutes_Run()    } }  ;
      } }, ;
      { "HixStyle", { ;
      { "Acl",              {|| HIX_TestHixstyleAcl_Run()          } }, ;
      { "Sets",             {|| HIX_TestHixstyleHarbourSets_Run() } }, ;
      { "ConfigAutocreate", {|| HIX_TestConfigAutocreate_Run()    } }, ;
      { "UserHooks",        {|| HIX_TestUserHooks_Run()           } }  ;
      } }, ;
      { "Auth & Security", { ;
      { "JWT",          {|| HIX_TestJwt_Run()         } }, ;
      { "JwtScope",     {|| HIX_TestJwtScope_Run()    } }, ;
      { "Sessions",     {|| HIX_TestSession_Run()     } }, ;
      { "Sessions-File", {|| HIX_TestSessionFile_Run() } }, ;
      { "AuthSession",  {|| HIX_TestAuthSession_Run() } }, ;
      { "Csrf",         {|| HIX_TestCsrf_Run()        } }, ;
      { "Keys",         {|| HIX_TestKeys_Run()        } }, ;
      { "Password",     {|| HIX_TestPassword_Run()    } }, ;
      { "Permissions",  {|| HIX_TestPermissions_Run() } }, ;
      { "Pentest (15sec aprox)",      {|| HIX_TestSecurity_Run()    } }  ;
      } }, ;
      { "Middleware", { ;
      { "MW-Built-In", {|| HIX_TestMw_Run()          } }, ;
      { "MwAutoApply", {|| HIX_TestMwAutoApply_Run() } }, ;
      { "LoaderSession", {|| HIX_TestLoaderSession_Run() } }, ;
      { "LoaderCache",   {|| HIX_TestLoaderCache_Run()   } }, ;
      { "MwFlush",     {|| HIX_TestMwFlush_Run()     } }, ;
      { "MwSystem",    {|| HIX_TestMwSystem_Run()    } }, ;
      { "Flash",       {|| HIX_TestFlash_Run()       } }, ;
      { "Validator",   {|| HIX_TestValidator_Run()   } }  ;
      } }, ;
      { "Transport", { ;
      { "WebSocket", {|| HIX_TestWebSocket_Run() } }, ;
      { "WsDetector", {|| HIX_TestWsDetector_Run() } }, ;
      { "WSS",       {|| HIX_TestWSS_Run()       } }, ;
      { "SSL",       {|| HIX_TestSSL_Run()       } }, ;
      { "LongPoll",  {|| HIX_TestLongPoll_Run()  } }, ;
      { "SSE",           {|| HIX_TestSSE_Run()                     } }, ;
      { "USendChunkPro", {|| HIX_TestUSendChunkPropagate_Run()      } }, ;
      { "PeerAlive",     {|| HIX_TestPeerAlive_Run()                 } }, ;
      { "Chunked",   {|| HIX_TestChunked_Run()   } }, ;
      { "Multipart", {|| HIX_TestMultipart_Run() } }, ;
      { "Gzip",      {|| HIX_TestGzip_Run()      } }  ;
      } }, ;
      { "Network", { ;
      { "IP",       {|| HIX_TestIP_Run()       } }, ;
      { "Proxied",  {|| HIX_TestProxied_Run()  } }, ;
      { "Firewall", {|| HIX_TestFirewall_Run() } }, ;
      { "Proxy",    {|| HIX_TestProxy_Run()    } }, ;
      { "Accept",   {|| HIX_TestAccept_Run()   } }  ;
      } }, ;
      { "Views & Exec", { ;
      { "ExecutePrg",   {|| HIX_TestExecutePrg_Run() } }, ;
      { "ExecuteHrb",   {|| HIX_TestExecuteHrb_Run() } }, ;
      { "Views",        {|| HIX_TestViews_Run()         } }, ;
      { "ViewPerf",     {|| HIX_TestViewPerf_Run()         } }, ;
      { "VCacheMetrics", {|| HIX_TestVCacheMetrics_Run()  } }, ;
      { "ViewErrors",   {|| HIX_TestViewErrors_Run()  } }, ;
      { "ViewCodeErr",  {|| HIX_TestViewCodeErr_Run() } }, ;
      { "ViewCrossHrb", {|| HIX_TestViewCrossHrb_Run() } }  ;
      } }, ;
      { "Other", { ;
      { "Error",  {|| HIX_TestError_Run()  } }, ;
      { "Echo",   {|| HIX_TestEcho_Run()   } }, ;
      { "Info",   {|| HIX_TestInfo_Run()   } }, ;
      { "AdminSetupApi", {|| HIX_TestAdminSetupApi_Run() } }, ;
      { "Admin",         {|| HIX_TestAdmin_Run()         } }, ;
      { "Abort",  {|| HIX_TestAbort_Run()  } }, ;
      { "Zombie", {|| HIX_TestZombie_Run() } }  ;
      } }, ;
      { "Extras", { ;
      { "UCurl", {|| HIX_TestUCurl_Run() } }  ;
      } }, ;
      { "Audit", { ;
      { "A0101 macro-eval router",     {|| HIX_TestAudit_A0101_Run() } }, ;
      { "A0102 path traversal decode",  {|| HIX_TestAudit_A0102_Run() } }, ;
      { "A0103 symlink escape",         {|| HIX_TestAudit_A0103_Run() } }, ;
      { "A0104 multipart filename",     {|| HIX_TestAudit_A0104_Run() } }, ;
      { "A0105 header injection",       {|| HIX_TestAudit_A0105_Run() } }, ;
      { "A0106 status clamp",           {|| HIX_TestAudit_A0106_Run() } }, ;
      { "A0107 jwt timing",             {|| HIX_TestAudit_A0107_Run() } }, ;
      { "A0108 token timing",           {|| HIX_TestAudit_A0108_Run() } }, ;
      { "A0109 jwt alg none",           {|| HIX_TestAudit_A0109_Run() } }, ;
      { "A0110 jwt claims binding",     {|| HIX_TestAudit_A0110_Run() } }, ;
      { "A0111 session sid entropy",    {|| HIX_TestAudit_A0111_Run() } }, ;
      { "A0112 token gen rng",          {|| HIX_TestAudit_A0112_Run() } }, ;
      { "A0113 xff trust list",         {|| HIX_TestAudit_A0113_Run() } }, ;
      { "A0114 ratelimit anomaly ip",   {|| HIX_TestAudit_A0114_Run() } }, ;
      { "A0115 admin panel bypass",     {|| HIX_TestAudit_A0115_Run() } }, ;
      { "A0116 hardcoded secrets",      {|| HIX_TestAudit_A0116_Run() } }, ;
      { "A0117 regex redos guard",      {|| HIX_TestAudit_A0117_Run() } }, ;
      { "A0118 session file hmac",      {|| HIX_TestAudit_A0118_Run() } }, ;
      { "A0119 session fixation",       {|| HIX_TestAudit_A0119_Run() } }, ;
      { "A0120 gc toctou",              {|| HIX_TestAudit_A0120_Run() } }, ;
      { "A0121 xss error page",         {|| HIX_TestAudit_A0121_Run() } }, ;
      { "A0122 slowloris deadline",     {|| HIX_TestAudit_A0122_Run() } }, ;
      { "A0123 body size limit",        {|| HIX_TestAudit_A0123_Run() } }, ;
      { "A0124 json depth guard",       {|| HIX_TestAudit_A0124_Run() } }, ;
      { "A0125 route regex escape",     {|| HIX_TestAudit_A0125_Run() } }, ;
      { "A0127 view expr curly guard",  {|| HIX_TestAudit_A0127_Run() } }, ;
      { "A0128 html encode robust",     {|| HIX_TestAudit_A0128_Run() } }, ;
      { "A0126 thread join detach",     {|| HIX_TestAudit_A0126_Run() } }, ;
      { "A0201 server globals mutex",   {|| HIX_TestAudit_A0201_Run() } }, ;
      { "A0202 pool shutdown timeout",  {|| HIX_TestAudit_A0202_Run() } }, ;
      { "A0203 ws conn mutex",          {|| HIX_TestAudit_A0203_Run() } }, ;
      { "A0204 ws callbacks try/catch", {|| HIX_TestAudit_A0204_Run() } }, ;
      { "A0205 ws mutex lazy race",     {|| HIX_TestAudit_A0205_Run() } }, ;
      { "A0206 route disp lazy dcl",    {|| HIX_TestAudit_A0206_Run() } }, ;
      { "A0207 err log seq race",       {|| HIX_TestAudit_A0207_Run() } }, ;
      { "A0208 logger exception safety",{|| HIX_TestAudit_A0208_Run() } }, ;
      { "A0209 dbf alias thread aff",   {|| HIX_TestAudit_A0209_Run() } }, ;
      { "A0210 worker http ctx cleanup",{|| HIX_TestAudit_A0210_Run() } }, ;
      { "A0211 body bound precount",    {|| HIX_TestAudit_A0211_Run() } }, ;
      { "A0212 mutex timeout consist",  {|| HIX_TestAudit_A0212_Run() } }, ;
      { "A0213 io write backoff",       {|| HIX_TestAudit_A0213_Run() } }, ;
      { "A03101 method substring match",{|| HIX_TestAudit_A03101_Run() } }, ;
      { "A03102 404 context loss",      {|| HIX_TestAudit_A03102_Run() } }, ;
      { "A03103-5 router+304 fixes",    {|| HIX_TestAudit_A03103_Run() } }, ;
      { "A03106 public fallback asymm", {|| HIX_TestAudit_A03106_Run() } }, ;
      { "A03107 path norm dedup",       {|| HIX_TestAudit_A03107_Run() } }, ;
      { "A03201 cors wildcard+auth",    {|| HIX_TestAudit_A03201_Run() } }, ;
      { "A03202 firewall ipv6 scope",   {|| HIX_TestAudit_A03202_Run() } }, ;
      { "A03203 ratelimit sliding win", {|| HIX_TestAudit_A03203_Run() } }, ;
      { "A03204 anomaly static race",   {|| HIX_TestAudit_A03204_Run() } }, ;
      { "A03302 json parseerror masked", {|| HIX_TestAudit_A03302_Run() } }, ;
      { "A03303 cookie rfc6265 quoted",  {|| HIX_TestAudit_A03303_Run() } }, ;
      { "A03304 setcookie injection san", {|| HIX_TestAudit_A03304_Run() } }, ;
      { "A03305 cookie case sensitivity", {|| HIX_TestAudit_A03305_Run() } }, ;
      { "A03306 urldecode nullbyte",      {|| HIX_TestAudit_A03306_Run() } }, ;
      { "A03307 validate macro cache",    {|| HIX_TestAudit_A03307_Run() } }, ;
      { "A03308 replacevars regex escape", {|| HIX_TestAudit_A03308_Run() } }, ;
      { "A03401 loadconfig cache bypass",  {|| HIX_TestAudit_A03401_Run() } }, ;
      { "A03402 config corrupt json warn", {|| HIX_TestAudit_A03402_Run() } }, ;
      { "A03403 admin password hmac",      {|| HIX_TestAudit_A03403_Run() } }, ;
      { "A03405 loader mutex race",         {|| HIX_TestAudit_A03405_Run() } }, ;
      { "A03406 loader hrb stale hash",     {|| HIX_TestAudit_A03406_Run() } }, ;
      { "A03407 loader dep cycle limit",    {|| HIX_TestAudit_A03407_Run() } }, ;
      { "A03408 pool lock timeout",          {|| HIX_TestAudit_A03408_Run() } }, ;
      { "A03409 pool max size dos",          {|| HIX_TestAudit_A03409_Run() } }, ;
      { "A03410 dbf update rlock finally",   {|| HIX_TestAudit_A03410_Run() } }, ;
      { "A03411 dbf rlock spinlock sleep",   {|| HIX_TestAudit_A03411_Run() } }, ;
      { "A03501 metrics inc hb_hgetdef",     {|| HIX_TestAudit_A03501_Run() } }, ;
      { "A03502 constanteq length precheck", {|| HIX_TestAudit_A03502_Run() } }, ;
      { "A04012 trailing slash route match", {|| HIX_TestAudit_A04012_Run() } }, ;
      { "A04013 cookie secure flag https",   {|| HIX_TestAudit_A04013_Run() } }, ;
      { "A04014 constanteq shared helper",   {|| HIX_TestAudit_A04014_Run() } }, ;
      { "SafeFs root guard",                 {|| HIX_TestSafeFs_Run()      } }, ;
      { "B1R1 routes read no lock",          {|| HIX_TestAudit_B1R1_Run()  } }, ;
      { "B1R2 reload atomic swap no 404",   {|| HIX_TestAudit_B1R2_Run()  } }, ;
      { "B1R3 respond double call guard",   {|| HIX_TestAudit_B1R3_Run()  } }, ;
      { "B1R4 sse conn mutex broadcast",    {|| HIX_TestAudit_B1R4_Run()  } }, ;
      { "B1R5 init procedure lazy mutex",   {|| HIX_TestAudit_B1R5_Run()  } }, ;
      { "B1W1 ws ctrl frames conn mutex",   {|| HIX_TestAudit_B1W1_Run()  } }, ;
      { "B1W61 ws large frame ext len",     {|| HIX_TestAudit_B1W61_Run() } }, ;
      { "B1W63 ws ping config from pool",   {|| HIX_TestAudit_B1W63_Run() } }, ;
      { "B1W3 ws cleanup on frame loop exc", {|| HIX_TestAudit_B1W3_Run()  } }, ;
      { "B1W4 ws fin sets lconnclosed",      {|| HIX_TestAudit_B1W4_Run()  } }, ;
      { "B1S4 session store init procedure", {|| HIX_TestAudit_B1S4_Run()  } }, ;
      { "B1S1 session hash isolated per ctx",{|| HIX_TestAudit_B1S1_Run()  } }, ;
      { "B1S2 session file atomic write",    {|| HIX_TestAudit_B1S2_Run()  } }, ;
      { "B1S3 session gc hmac recheck",      {|| HIX_TestAudit_B1S3_Run()  } }, ;
      { "B1W2 ssl mutex per conn serialize", {|| HIX_TestAudit_B1W2_Run()  } }, ;
      { "B1W62 ws continuation reassembly",  {|| HIX_TestAudit_B1W62_Run() } }, ;
      { "B1W5 wss pool segregation",         {|| HIX_TestAudit_B1W5_Run()  } }, ;
      { "B1A1516 session no hardcoded key",  {|| HIX_TestAudit_B1A1516_Run() } }, ;
      { "C01 cookie sid path traversal",     {|| HIX_TestAuditC1_Run()      } }, ;
      { "C02 hardcoded fallback keys",       {|| HIX_TestAuditC2_Run()      } }, ;
      { "C04 classic mode acl bypass",       {|| HIX_TestAuditC4_Run()      } }, ;
      { "C05 hrb cache sin verificar",       {|| HIX_TestAuditC5_Run()      } }, ;
      { "C06 ws handshake sin validar",      {|| HIX_TestAuditC6_Run()      } }, ;
      { "C07 uview path traversal",          {|| HIX_TestAuditC7_Run()      } }, ;
      { "C08 sin middleware global",         {|| HIX_TestAuditC8_Run()      } }, ;
      { "C09 auth thread static reset",      {|| HIX_TestAuditC9_Run()      } }, ;
      { "A01 sessions concurrent save",      {|| HIX_TestAuditA1_Run()      } }, ;
      { "A02 sessions tombstone revive",     {|| HIX_TestAuditA2_Run()      } }, ;
      { "A03 login rotates sid",             {|| HIX_TestAuditA3_Run()      } }, ;
      { "A04 session empty key",             {|| HIX_TestAuditA4_Run()      } }, ;
      { "A05 admin token revocation",        {|| HIX_TestAuditA5_Run()      } }, ;
      { "A06 admin setup race",              {|| HIX_TestAuditA6_Run()      } }, ;
      { "A07 session max lifetime",          {|| HIX_TestAuditA7_Run()      } }, ;
      { "A08 admin login brute + csrf",      {|| HIX_TestAuditA8_Run()      } }, ;
      { "A11 keys csprng + persist",         {|| HIX_TestAuditA11_Run()     } }, ;
      { "A12 session crypt + gc",            {|| HIX_TestAuditA12_Run()     } }, ;
      { "A13 csrf rotate + mtx pool",        {|| HIX_TestAuditA13_Run()     } }, ;
      { "A14 cookie hardening",              {|| HIX_TestAuditA14_Run()     } }, ;
      { "B01 ws frame parser hardening",     {|| HIX_TestAuditB1_Run()      } }, ;
      { "B02 ws ping challenge-response",    {|| HIX_TestAuditB2_Run()      } }, ;
      { "B04 tls lock only during I/O",      {|| HIX_TestAuditB4_Run()      } }, ;
      { "B05 ws shutdown cooperative",       {|| HIX_TestAuditB5_Run()      } }, ;
      { "B06 ws conn limits total + per-ip", {|| HIX_TestAuditB6_Run()      } }, ;
      { "B08 ws send return + timeout",      {|| HIX_TestAuditB8_Run()      } }, ;
      { "B09 ws classifier header-aware",    {|| HIX_TestAuditB9_Run()      } }, ;
      { "B10 drain bounded + clamp ws cfg",  {|| HIX_TestAuditB10_Run()     } }, ;
      { "B12 tls min version + cipher list", {|| HIX_TestAuditB12_Run()     } }, ;
      { "H01 proxy IP format validation",    {|| HIX_TestAuditH1_Run()      } }, ;
      { "H02 jwt exp hardening",             {|| HIX_TestAuditH2_Run()      } }, ;
      { "H03 ratelimit buckets + gc",        {|| HIX_TestAuditH3_Run()      } }, ;
      { "H04 apikey hash + timing-safe",     {|| HIX_TestAuditH4_Run()      } }, ;
      { "H05 csrf strict + lapsus + admin",  {|| HIX_TestAuditH5_Run()      } }, ;
      { "H06 firewall/proxy fail-loud",      {|| HIX_TestAuditH6_Run()      } }, ;
      { "H07 admin pwd policy + legacy flag", {|| HIX_TestAuditH7_Run()     } }, ;
      { "H08 cors default + strict preflight",{|| HIX_TestAuditH8_Run()     } }, ;
      { "H09 secheaders hsts + ref + perm",  {|| HIX_TestAuditH9_Run()      } }, ;
      { "H10 host validation + strict",      {|| HIX_TestAuditH10_Run()     } }, ;
      { "H11 bodylimit strict CL + chunked", {|| HIX_TestAuditH11_Run()     } }, ;
      { "H12 error leak prod vs dev",        {|| HIX_TestAuditH12_Run()     } }, ;
      { "H13 entropy chunk unified",         {|| HIX_TestAuditH13_Run()     } }, ;
      { "H15 anomaly default off + enable",  {|| HIX_TestAuditH15_Run()     } }, ;
      { "H16 accesslog sanitize + realip",   {|| HIX_TestAuditH16_Run()     } }, ;
      { "D01 pool dispatch admission race",  {|| HIX_TestAuditD1_Run()      } }, ;
      { "D02 pool stop serialized with disp",{|| HIX_TestAuditD2_Run()      } }, ;
      { "D03 pool stop global deadline",     {|| HIX_TestAuditD3_Run()      } }, ;
      { "D04 pool confirm exits post deadln",{|| HIX_TestAuditD4_Run()      } }, ;
      { "D07 request respond mutex guard",   {|| HIX_TestAuditD7_Run()      } }, ;
      { "D08 504 forces keepalive close",    {|| HIX_TestAuditD8_Run()      } }, ;
      { "D09 zombie gc + cap + stuck freno", {|| HIX_TestAuditD9_Run()      } }, ;
      { "D11 http pipelining buffer cPend",  {|| HIX_TestAuditD11_Run()     } }, ;
      { "D12 body truncated reject 400",     {|| HIX_TestAuditD12_Run()     } }, ;
      { "D13 body read deadline regression", {|| HIX_TestAuditD13_Run()     } }, ;
      { "D14 431 request header fields toolg",{|| HIX_TestAuditD14_Run()    } }, ;
      { "D15 request line + header strictness",{|| HIX_TestAuditD15_Run()   } }, ;
      { "D16 dup headers reject+combine",    {|| HIX_TestAuditD16_Run()     } }, ;
      { "D17 drain body any method CL>0",    {|| HIX_TestAuditD17_Run()     } }, ;
      { "I   config http sincera (2.7.0)",   {|| HIX_TestAuditI_Run()       } }, ;
      { "C01 admin creds round-trip",   {|| HIX_TestC01_Run()      } }, ;
      { "A01 app.env default dev",      {|| HIX_TestA01_Run()      } }, ;
      { "A02 weak/published keys",      {|| HIX_TestA02_Run()      } }, ;
      { "A05 corrupt config overwrite", {|| HIX_TestA05_Run()      } }, ;
      { "A06 fail-open required keys",  {|| HIX_TestA06_Run()      } }, ;
      { "A07 /hix-slow DoS amplifier",  {|| HIX_TestA07_Run()      } }, ;
      { "A08 keep-alive kill switch",   {|| HIX_TestA08_Run()      } }, ;
      { "A10 SSE/longpoll public",      {|| HIX_TestA10_Run()      } }, ;
      { "M01 placebo keys host_prefix", {|| HIX_TestM01_Run()      } }, ;
      { "M02 pool_http clamps",         {|| HIX_TestM02_Run()      } }, ;
      { "M03 prod default hardening",   {|| HIX_TestM03_Run()      } }, ;
      { "M04 aead aes-256-gcm",         {|| HIX_TestM04_Run()      } }, ;
      { "M10 ws origin cswsh",          {|| HIX_TestM10_Run()      } }, ;
      { "M11 dispatcher blacklist",     {|| HIX_TestM11_Run()      } }, ;
      { "M13 cookie secure real scheme",{|| HIX_TestM13_Run()      } }, ;
      { "M14 wdo tls default",          {|| HIX_TestM14_Run()      } }, ;
      { "A09 fail-closed CSPRNG",       {|| HIX_TestA09_Run()      } }, ;
      { "MW/BasicAuth http basic 401/200",   {|| HIX_TestMwBasicAuth_Run()  } }, ;
      { "MW/HttpsRedirect 301 to https",     {|| HIX_TestMwHttpsRedirect_Run() } }, ;
      { "MW/CtGuard 415 unsupported media",  {|| HIX_TestMwCtGuard_Run()    } }, ;
      { "D18 echo buffer mutex race",        {|| HIX_TestAuditD18_Run()     } }, ;
      { "D20 pool/server lifecycle idempot", {|| HIX_TestAuditD20_Run()     } }, ;
      { "E01 admin mutate same-origin",      {|| HIX_TestAuditE1_Run()      } }, ;
      { "E02 sse channel auth hook",         {|| HIX_TestAuditE2_Run()      } }, ;
      { "E05 longpoll channel auth hook",    {|| HIX_TestAuditE5_Run()      } }, ;
      { "E04 longpoll timeout clamp",        {|| HIX_TestAuditE4_Run()      } }, ;
      { "E03 sse frame multiline + crlf",    {|| HIX_TestAuditE3_Run()      } }, ;
      { "E14 longpoll push serialize + cnt", {|| HIX_TestAuditE14_Run()     } }, ;
      { "E12 sse broadcast snapshot filter", {|| HIX_TestAuditE12_Run()     } }, ;
      { "E13 sse/lp channel gc + cap",       {|| HIX_TestAuditE13_Run()     } }, ;
      { "E06 route group atomic swap",       {|| HIX_TestAuditE6_Run()      } }, ;
      { "E07 route reload broken json 400",  {|| HIX_TestAuditE7_Run()      } }, ;
      { "E08 uroute url-encode params",      {|| HIX_TestAuditE8_Run()      } }, ;
      { "E09 pattern regex metachars escape",{|| HIX_TestAuditE9_Run()      } }, ;
      { "E16 log sanitize crlf line-forging", {|| HIX_TestAuditE16_Run()    } }, ;
      { "E19 safefs fail-closed outside root",{|| HIX_TestAuditE19_Run()    } }, ;
      { "E20 hix-ping cors opt-in",           {|| HIX_TestAuditE20_Run()    } }, ;
      { "E10 sse classifier accept header",  {|| HIX_TestAuditE10_Run()     } }, ;
      { "E11 peek bytes 2048 longpoll deep", {|| HIX_TestAuditE11_Run()     } }, ;
      { "E15 admin next open-redirect",      {|| HIX_TestAuditE15_Run()     } }, ;
      { "E17 trace mod sanitize + jsonenc",  {|| HIX_TestAuditE17_Run()     } }, ;
      { "E18 routes.add action path safe",   {|| HIX_TestAuditE18_Run()     } }, ;
      { "F02 validator field default escape",{|| HIX_TestAuditF2_Run()      } }, ;
      { "F03 multipart crlf boundary strict",{|| HIX_TestAuditF3_Run()      } }, ;
      { "F07 env default prod fail-closed",  {|| HIX_TestAuditF7_Run()      } }, ;
      { "F06 view asset safe below-root",    {|| HIX_TestAuditF6_Run()      } }, ;
      { "F01 view cache content-hash atomic",{|| HIX_TestAuditF1_Run()      } }, ;
      { "F10 view cache key no basename",    {|| HIX_TestAuditF10_Run()     } }, ;
      { "F04 safefs blacklist + loader",     {|| HIX_TestAuditF4_Run()      } }, ;
      { "F11 validate expr hb_macroBlock",   {|| HIX_TestAuditF11_Run()     } }, ;
      { "F08 view cache lru eviction",       {|| HIX_TestAuditF8_Run()      } }, ;
      { "F09 gzip max bytes bypass",         {|| HIX_TestAuditF9_Run()      } }, ;
      { "Instinct/I01-I06 v2.7.4 review",    {|| HIX_TestInstinct_Run()     } }  ;
      } }  ;
      }
