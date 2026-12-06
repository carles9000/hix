/*-----------------------------------------------------------
  File ......: hix_test_audit_h4.prg
  Author.....: Charly 9000
  Created....: 2026-11-28
  Description: Regression test for audit finding H4 — API key
               middleware guardaba keys en plaintext y permitia
               un timing oracle via hash lookup string-match.

               Antes:
                 - `s_hApiKeys[ cKey ] := .T.` — key en claro en
                   memoria del proceso. Un dump leia todas.
                 - `hb_HHasKey( hKeys, cKey )` — lookup por hash
                   string, no constant-time respecto al tiempo
                   de comparacion interno.
                 - `oCtx:hData[ "api_key" ] := cKey` — key
                   plaintext queda disponible para downstream
                   (logs, metrics) y acaba filtrandose.

               Fix v2.5.23:
                 (1) Nuevo STATIC `_HixApiKeyHash(cKey)` =
                     hb_SHA256. `HIX_MwApiKeySetup` y
                     `HIX_MwApiKeyFactory` almacenan solo el
                     hash de cada key.
                 (2) `_HixApiKeyMatches` itera TODAS las entradas
                     con `HIX_ConstantEq` (sin cortocircuito) —
                     neutraliza timing oracle incluso con pocas
                     keys configuradas.
                 (3) `hData[ "api_key" ]` eliminado; sustituido
                     por `hData[ "api_key_hash" ]` (64 hex) +
                     `hData[ "api_key_prefix" ]` (12 hex) para
                     identificacion compacta en logs.
                 (4) Hooks: `HIX_MwApiKeyHashForTest`,
                     `HIX_MwApiKeyStoreForTest`.

  Usage      : ./app.exe --cli Audit/H04
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"

FUNCTION HIX_TestAuditH4_Run()
   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_LoadConfig()
   HIX_MetricsInit()

   TRY
      _SafeRun( hCtx, "H4.hash",   {|| _TestStoreContainsHashNotKey( hCtx ) } )
      _SafeRun( hCtx, "H4.plain",  {|| _TestStoreHasNoPlaintext(     hCtx ) } )
      _SafeRun( hCtx, "H4.ok",     {|| _TestValidKeyAccepted(        hCtx ) } )
      _SafeRun( hCtx, "H4.bad",    {|| _TestInvalidKeyRejected(      hCtx ) } )
      _SafeRun( hCtx, "H4.emp",    {|| _TestEmptyKeyRejected(        hCtx ) } )
      _SafeRun( hCtx, "H4.data",   {|| _TestContextCarriesHashNotKey( hCtx ) } )
      _SafeRun( hCtx, "H4.fact",   {|| _TestFactoryIsolated(         hCtx ) } )
      _SafeRun( hCtx, "H4.rotate", {|| _TestSetupResetsStore(        hCtx ) } )
   FINALLY
      HIX_MwApiKeySetup( {} )   // limpiar para no contaminar tests siguientes
   END

   HIX_MetricsClose()

RETURN hCtx

STATIC PROCEDURE _SafeRun( hCtx, cTag, bTest )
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
// 1-2. Verificar que las keys NO quedan en plaintext en memoria
// ============================================================
STATIC PROCEDURE _TestStoreContainsHashNotKey( hCtx )
   LOCAL hStore, cExpectedHash

   HIX_MwApiKeySetup( { "svc-key-1" } )
   hStore := HIX_MwApiKeyStoreForTest()
   cExpectedHash := HIX_MwApiKeyHashForTest( "svc-key-1" )

   HixTU_Check( hCtx, hb_HHasKey( hStore, cExpectedHash ), ;
      "H4.1 store contiene SHA-256(key)", ;
      "hash presente", iif( hb_HHasKey( hStore, cExpectedHash ), "T", "F" ) )
RETURN

STATIC PROCEDURE _TestStoreHasNoPlaintext( hCtx )
   LOCAL hStore

   HIX_MwApiKeySetup( { "plaintext-secret-999" } )
   hStore := HIX_MwApiKeyStoreForTest()

   HixTU_Check( hCtx, ! hb_HHasKey( hStore, "plaintext-secret-999" ), ;
      "H4.2 store NO contiene plaintext", ;
      ".F.", iif( hb_HHasKey( hStore, "plaintext-secret-999" ), "T", "F" ) )
RETURN

// ============================================================
// 3-5. Comportamiento end-to-end del middleware
// ============================================================
STATIC PROCEDURE _TestValidKeyAccepted( hCtx )
   LOCAL oReq, oCtx, lOk

   HIX_MwApiKeySetup( { "key-ok-1" } )

   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "key-ok-1"
   oCtx := THixContext():New( oReq )

   lOk := HIX_MwApiKey( oCtx )

   HixTU_Check( hCtx, lOk .AND. ! oCtx:lHandled, ;
      "H4.3 key correcta -> mw .T. y lHandled=.F.", ;
      "T/F", iif( lOk, "T", "F" ) + "/" + iif( oCtx:lHandled, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestInvalidKeyRejected( hCtx )
   LOCAL oReq, oCtx, lOk

   HIX_MwApiKeySetup( { "key-ok-1" } )

   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "attacker-guess"
   oCtx := THixContext():New( oReq )

   lOk := HIX_MwApiKey( oCtx )

   HixTU_Check( hCtx, ! lOk .AND. oCtx:lHandled, ;
      "H4.4 key invalida -> mw .F. y lHandled=.T.", ;
      "F/T", iif( lOk, "T", "F" ) + "/" + iif( oCtx:lHandled, "T", "F" ) )
RETURN

STATIC PROCEDURE _TestEmptyKeyRejected( hCtx )
   LOCAL oReq, oCtx, lOk

   HIX_MwApiKeySetup( { "key-ok-1" } )

   oReq := TMockRequest():New( "/api/x", "GET" )
   // sin header x-api-key -> Header() devuelve "" default
   oCtx := THixContext():New( oReq )

   lOk := HIX_MwApiKey( oCtx )

   HixTU_Check( hCtx, ! lOk .AND. oCtx:lHandled, ;
      "H4.5 sin header -> mw .F. y lHandled=.T.", ;
      "F/T", iif( lOk, "T", "F" ) + "/" + iif( oCtx:lHandled, "T", "F" ) )
RETURN

// ============================================================
// 6. hData expone el hash, nunca la key plaintext
// ============================================================
STATIC PROCEDURE _TestContextCarriesHashNotKey( hCtx )
   LOCAL oReq, oCtx, cKey, cHash, cPrefix
   LOCAL lHashOk, lNoPlainKey, lPrefixOk

   cKey := "unique-secret-key-42"
   HIX_MwApiKeySetup( { cKey } )

   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := cKey
   oCtx := THixContext():New( oReq )

   HIX_MwApiKey( oCtx )

   cHash   := HIX_MwApiKeyHashForTest( cKey )
   cPrefix := Left( cHash, 12 )

   lHashOk     := hb_HGetDef( oCtx:hData, "api_key_hash",   "" ) == cHash
   lNoPlainKey := ! hb_HHasKey( oCtx:hData, "api_key" )
   lPrefixOk   := hb_HGetDef( oCtx:hData, "api_key_prefix", "" ) == cPrefix

   HixTU_Check( hCtx, lHashOk .AND. lNoPlainKey .AND. lPrefixOk, ;
      "H4.6 hData tiene hash+prefix y NO plaintext", ;
      "T/T/T", ;
      iif( lHashOk, "T", "F" ) + "/" + ;
      iif( lNoPlainKey, "T", "F" ) + "/" + ;
      iif( lPrefixOk, "T", "F" ) )
RETURN

// ============================================================
// 7. Factory con set privado NO contamina el set global
// ============================================================
STATIC PROCEDURE _TestFactoryIsolated( hCtx )
   LOCAL bMw, oReq, oCtx, lFactoryOk, lGlobalRejected

   HIX_MwApiKeySetup( { "global-only" } )
   bMw := HIX_MwApiKeyFactory( { "factory-only" } )

   // Factory key debe entrar por la factory
   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "factory-only"
   oCtx := THixContext():New( oReq )
   lFactoryOk := Eval( bMw, oCtx )

   // Pero NO por el middleware global
   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "factory-only"
   oCtx := THixContext():New( oReq )
   lGlobalRejected := ! HIX_MwApiKey( oCtx )

   HixTU_Check( hCtx, lFactoryOk .AND. lGlobalRejected, ;
      "H4.7 factory set aislado del setup global", ;
      "T/T", ;
      iif( lFactoryOk, "T", "F" ) + "/" + iif( lGlobalRejected, "T", "F" ) )
RETURN

// ============================================================
// 8. Setup reemplaza el store completo (rotacion de keys)
// ============================================================
STATIC PROCEDURE _TestSetupResetsStore( hCtx )
   LOCAL oReq, oCtx, lOldRejected, lNewAccepted

   HIX_MwApiKeySetup( { "old-key" } )
   HIX_MwApiKeySetup( { "new-key" } )

   // old-key ya no es valida
   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "old-key"
   oCtx := THixContext():New( oReq )
   lOldRejected := ! HIX_MwApiKey( oCtx )

   // new-key si
   oReq := TMockRequest():New( "/api/x", "GET" )
   oReq:hHeaders[ "x-api-key" ] := "new-key"
   oCtx := THixContext():New( oReq )
   lNewAccepted := HIX_MwApiKey( oCtx )

   HixTU_Check( hCtx, lOldRejected .AND. lNewAccepted, ;
      "H4.8 Setup sustituye el store (rotacion limpia)", ;
      "T/T", ;
      iif( lOldRejected, "T", "F" ) + "/" + iif( lNewAccepted, "T", "F" ) )
RETURN
