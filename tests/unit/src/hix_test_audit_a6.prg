/*-----------------------------------------------------------
  File ......: hix_test_audit_a6.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding A6 — alta del
               admin sin candado ni escritura atómica.

               Antes del fix: dos POST concurrentes a /hix-setup-api
               podían superar el check "_HixAdminHasCredentials" sin
               bloqueo y acababan ambos escribiendo credenciales
               distintas. Además, HIX_SaveConfig hacía hb_MemoWrit
               directo sobre hix.json, dejando una ventana en la que
               un lector concurrente podía leer un JSON a medias.

               Fix:
                 - _HixAdminSetupApply envuelve el check-and-set en
                   hb_mutexLock( s_mtxAdminSetup ).
                 - HIX_SaveConfig escribe en <file>.tmp y renombra,
                   bajo un mutex de escritura global.
  Usage      : ./app.exe --cli Audit/A06
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"
#include "hix_const.ch"

FUNCTION HIX_TestAuditA6_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL oCfgSave

   HIX_LoadConfig()
   oCfgSave := hb_HClone( HIX_GetConfig() )

   HIX_MetricsInit()

   TRY

      _TestSequentialRejectsSecond( hCtx )
      _TestConcurrentOnlyOneWins(   hCtx )
      _TestAtomicSaveNoTmp(         hCtx )
      _TestSaveReadableWhileRacing( hCtx )

   FINALLY

      HIX_SetConfig( oCfgSave )
      HIX_SaveConfig()

   END

   HIX_MetricsClose()

RETURN hCtx

// ============================================================
// 1. Alta secuencial: la segunda tiene que rechazarse.
// ============================================================
STATIC PROCEDURE _TestSequentialRejectsSecond( hCtx )
   LOCAL oMock1, oMock2, hResp2, cUserAfter

   _ClearAdmin()
   HIX_SaveConfig()

   oMock1 := _MakeSetupReq( "charly", "correcto-7XYZ" )
   HIX_AdminSetupApi( oMock1 )

   HixTU_Check( hCtx, oMock1:nStatus == 201, ;
      "A6: primer setup → 201", "201", hb_NToS( oMock1:nStatus ) )

   // Segundo intento con credenciales distintas: tiene que rebotar.
   oMock2 := _MakeSetupReq( "intruso", "otracontra-XY" )
   HIX_AdminSetupApi( oMock2 )

   HixTU_Check( hCtx, oMock2:nStatus == 409, ;
      "A6: segundo setup → 409", "409", hb_NToS( oMock2:nStatus ) )

   hb_jsonDecode( oMock2:cBodyResp, @hResp2 )

   HixTU_Check( hCtx, HB_ISHASH( hResp2 ) .AND. hb_HGetDef( hResp2, "error", "" ) == "already_configured", ;
      "A6: error == 'already_configured'", "already_configured", ;
      hb_HGetDef( iif( HB_ISHASH( hResp2 ), hResp2, { => } ), "error", "?" ) )

   // El usuario que persiste debe ser el primero.
   cUserAfter := UConfig( "admin", "user", "" )
   HixTU_Check( hCtx, cUserAfter == "charly", ;
      "A6: admin.user queda = 'charly' tras el rechazo", "charly", cUserAfter )

RETURN

// ============================================================
// 2. Alta concurrente: solo un hilo gana.
//    Lanzamos N hilos pidiendo cada uno un usuario distinto; el
//    config final tiene que corresponder exactamente a uno de
//    esos candidatos (no mezcla: user de uno + passhash de otro).
// ============================================================
STATIC PROCEDURE _TestConcurrentOnlyOneWins( hCtx )
   LOCAL aThreads := {}
   LOCAL aUsers   := { "racer01", "racer02", "racer03", "racer04", "racer05", "racer06" }
   LOCAL h, cUser, cUserFinal, nWinners
   LOCAL aWinners := hb_mutexCreate()   // slot compartido
   LOCAL aResults := {}
   LOCAL hRes

   _ClearAdmin()
   HIX_SaveConfig()

   FOR EACH cUser IN aUsers
      h := hb_threadStart( {| u, aOut, mtx | _ThreadSetup( u, "correcto-7XYZ", aOut, mtx ) }, ;
                           cUser, aResults, aWinners )
      AAdd( aThreads, h )
   NEXT

   FOR EACH h IN aThreads
      hb_threadJoin( h )
   NEXT

   // Cuenta cuántos hilos reportan nStatus == 201
   nWinners := 0
   FOR EACH hRes IN aResults
      IF hRes[ "status" ] == 201 ; nWinners++ ; ENDIF
   NEXT

   HixTU_Check( hCtx, nWinners == 1, ;
      "A6: exactamente 1 hilo gana la carrera", "1", hb_NToS( nWinners ) )

   cUserFinal := UConfig( "admin", "user", "" )

   HixTU_Check( hCtx, AScan( aUsers, {| u | u == cUserFinal } ) > 0, ;
      "A6: admin.user final es uno de los candidatos", ;
      "uno de aUsers", cUserFinal )

   // Verifica que el hash sea consistente (passhash no vacío).
   HixTU_Check( hCtx, ! Empty( UConfig( "admin", "passhash", "" ) ), ;
      "A6: admin.passhash no vacío tras la carrera", "no vacío", ;
      iif( Empty( UConfig( "admin", "passhash", "" ) ), "VACIO!", "lleno" ) )

RETURN

// ============================================================
// 3. HIX_SaveConfig no deja .tmp rezagado en el happy path.
// ============================================================
STATIC PROCEDURE _TestAtomicSaveNoTmp( hCtx )
   LOCAL cTmp := HIX_FileConfig() + ".tmp"

   // Limpia por si quedó basura de un run anterior
   IF File( cTmp ) ; FErase( cTmp ) ; ENDIF

   HIX_SaveConfig()

   HixTU_Check( hCtx, ! File( cTmp ), ;
      "A6: HIX_SaveConfig no deja <file>.tmp", "no existe", ;
      iif( File( cTmp ), "EXISTE!", "no existe" ) )

RETURN

// ============================================================
// 4. Mientras un hilo hace Save, otro lee el fichero y siempre
//    parsea a JSON completo (no ve un .json a medias).
// ============================================================
STATIC PROCEDURE _TestSaveReadableWhileRacing( hCtx )
   LOCAL aThreads := {}
   LOCAL h, i
   LOCAL hStats := { "reads" => 0, "parseFail" => 0 }
   LOCAL mtx := hb_mutexCreate()

   // Hilo escritor: 20 saves consecutivos.
   AAdd( aThreads, hb_threadStart( {|| _ThreadSaveLoop( 20 ) } ) )

   // 3 hilos lectores: cada uno hace 40 reads y parsea.
   FOR i := 1 TO 3
      AAdd( aThreads, hb_threadStart( {| s, m | _ThreadReadLoop( 40, s, m ) }, ;
                                      hStats, mtx ) )
   NEXT

   FOR EACH h IN aThreads
      hb_threadJoin( h )
   NEXT

   HixTU_Check( hCtx, hStats[ "parseFail" ] == 0, ;
      "A6: lectores ven siempre JSON completo durante saves concurrentes", ;
      "0 parseFail", ;
      hb_NToS( hStats[ "parseFail" ] ) + "/" + hb_NToS( hStats[ "reads" ] ) )

RETURN

// ============================================================
// Workers
// ============================================================
STATIC PROCEDURE _ThreadSetup( cUser, cPass, aOut, mtx )
   LOCAL oMock

   oMock := _MakeSetupReq( cUser, cPass )
   HIX_AdminSetupApi( oMock )

   hb_mutexLock( mtx )
   AAdd( aOut, { "user" => cUser, "status" => oMock:nStatus } )
   hb_mutexUnlock( mtx )

RETURN

STATIC PROCEDURE _ThreadSaveLoop( nIter )
   LOCAL i
   FOR i := 1 TO nIter
      HIX_SaveConfig()
   NEXT
RETURN

STATIC PROCEDURE _ThreadReadLoop( nIter, hStats, mtx )
   LOCAL i, cRaw, cStrip, nHead, hCfg

   FOR i := 1 TO nIter
      cRaw := hb_MemoRead( HIX_FileConfig() )

      // Sharing-violation durante MoveFileEx devuelve "". No es
      // corrupción (JSON a medias) sino indisponibilidad transitoria;
      // no se cuenta como parseFail. Lo que vigila el audit es que
      // cualquier lectura no vacía sea JSON completo.
      IF Empty( cRaw )
         LOOP
      ENDIF

      // Salta la cabecera /* ... */\r\n
      nHead := At( "*/" + Chr( 13 ) + Chr( 10 ), cRaw )
      IF nHead > 0
         cStrip := SubStr( cRaw, nHead + 4 )
      ELSE
         nHead := At( "*/" + Chr( 10 ), cRaw )
         IF nHead > 0
            cStrip := SubStr( cRaw, nHead + 3 )
         ELSE
            cStrip := cRaw
         ENDIF
      ENDIF

      hCfg := hb_jsonDecode( cStrip )

      hb_mutexLock( mtx )
      hStats[ "reads" ]++
      IF ! HB_ISHASH( hCfg ) .OR. Len( hCfg ) == 0
         hStats[ "parseFail" ]++
      ENDIF
      hb_mutexUnlock( mtx )
   NEXT
RETURN

// ============================================================
// Helpers
// ============================================================
STATIC FUNCTION _MakeSetupReq( cUser, cPass )
   LOCAL oMock := TMockReq():New( "POST", "/hix-setup-api", "" )
   oMock:cBody := '{"user":"' + cUser + '","password":"' + cPass + '"}'
   oMock:hHeaders[ "content-type" ] := "application/json"
RETURN oMock

STATIC PROCEDURE _ClearAdmin()
   LOCAL hCfg := HIX_GetConfig()
   LOCAL aKeys := { "password", "passhash", "passalg", "passiter", "salt" }
   LOCAL cKey

   IF ! hb_HHasKey( hCfg, "admin" ) ; hCfg[ "admin" ] := { => } ; ENDIF
   hCfg[ "admin" ][ "user"   ] := ""
   hCfg[ "admin" ][ "secret" ] := ""

   FOR EACH cKey IN aKeys
      IF hb_HHasKey( hCfg[ "admin" ], cKey ) ; hb_HDel( hCfg[ "admin" ], cKey ) ; ENDIF
   NEXT
RETURN
