/*-----------------------------------------------------------
  File .......: hix_test_c01.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Description: Regression test for security audit finding C-01 — admin
               PBKDF2 credentials lost on hix.json reload.

               Root cause: HIX_ValidConfig() in src/hix_config_data.prg
               rebuilds the config hash from defaults and only overlays
               declared keys. The admin section overlay (lines 426-434)
               merges user/password/secret/password_min_length/
               disable_legacy_login but NOT passhash/passalg/passiter/
               salt. Those keys are written by _HixAdminSetupApply()
               in hix_admin.prg:461-483 and checked by
               _HixAdminHasCredentials() in hix_admin.prg:419-427.

               After reload, HIX_LoadConfig() in hix_config.prg:160
               calls ValidConfig, then compares MD5 at :161. Since
               passhash is filtered out, MD5 differs and SaveConfig
               at :170 overwrites the file without those keys.

               Invariants (must hold once fixed):
                 1) passhash/passalg/passiter/salt survive in memory
                    after HIX_LoadConfig() from a file that had them.
                 2) The same keys survive in the on-disk file after
                    reload (no silent overwrite).
                 3) _HixAdminHasCredentials() returns .T. post-reload
                    (via public UConfig lookup here).

  Usage      : ./app.exe --cli C01
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestC01_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTmpDir, cTmpFile

   HIX_MetricsInit()

   cTmpDir  := hb_DirBase() + "tmp_c01" + hb_ps()
   cTmpFile := cTmpDir + "hix.json"

   hb_DirCreate( cTmpDir )

   TRY
      _SafeC01( hCtx, "C01.memory.passhash",     {|| _C01_MemoryPasshash( hCtx, cTmpFile )    } )
      _SafeC01( hCtx, "C01.memory.passalg",      {|| _C01_MemoryPassalg( hCtx, cTmpFile )     } )
      _SafeC01( hCtx, "C01.memory.passiter",     {|| _C01_MemoryPassiter( hCtx, cTmpFile )    } )
      _SafeC01( hCtx, "C01.memory.salt",         {|| _C01_MemorySalt( hCtx, cTmpFile )        } )
      _SafeC01( hCtx, "C01.disk.preserved",      {|| _C01_DiskPreserved( hCtx, cTmpFile )     } )
      _SafeC01( hCtx, "C01.has.credentials",     {|| _C01_HasCredentials( hCtx, cTmpFile )    } )
      // [C-01 segunda pasada]
      _SafeC01( hCtx, "C01.allow_no_origin",     {|| _C01_AllowNoOrigin( hCtx, cTmpFile )     } )
      _SafeC01( hCtx, "C01.login_params",        {|| _C01_LoginParams( hCtx, cTmpFile )       } )
      _SafeC01( hCtx, "C01.half_baked_predicate",{|| _C01_HalfBakedPredicate( hCtx, cTmpFile )} )
      _SafeC01( hCtx, "C01.half_baked_clean",    {|| _C01_HalfBakedClean( hCtx, cTmpFile )    } )
   FINALLY
      // Cleanup: borrar fichero temporal y directorio
      IF File( cTmpFile )              ; FErase( cTmpFile )              ; ENDIF
      IF File( cTmpFile + ".tmp" )     ; FErase( cTmpFile + ".tmp" )     ; ENDIF
      hb_DirRemoveAll( cTmpDir )

      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeC01( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _C01_Build — escribe hix.json con credenciales admin PBKDF2
// y fuerza HIX_LoadConfig() sobre él. Devuelve el hash cargado
// en memoria (snapshot via HIX_GetConfig()).
// ============================================================
STATIC FUNCTION _C01_Build( cFile )

   LOCAL hCfg

   // Minimal valid config con admin PBKDF2
   hCfg := { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { ;
         "enabled"  => .T., ;
         "user"     => "admin", ;
         "secret"   => "0123456789abcdef0123456789abcdef", ;
         "passalg"  => "pbkdf2-hmac-sha256", ;
         "passiter" => 600000, ;
         "salt"     => "deadbeefcafebabe1234567890abcdef", ;
         "passhash" => "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface" ;
      } ;
   }

   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )

   // Force reload from the explicit path (bypasses the idempotent cache)
   HIX_LoadConfig( cFile, .T. )

RETURN HIX_GetConfig()


// ============================================================
// Invariantes memoria tras recarga
// ============================================================
STATIC PROCEDURE _C01_MemoryPasshash( hCtx, cFile )

   LOCAL cVal

   _C01_Build( cFile )
   cVal := UConfig( "admin", "passhash", "" )

   HixTU_Check( hCtx, ! Empty( cVal ), ;
      "C01: admin.passhash sobrevive a HIX_LoadConfig", "non-empty", cVal )

RETURN


STATIC PROCEDURE _C01_MemoryPassalg( hCtx, cFile )

   LOCAL cVal

   _C01_Build( cFile )
   cVal := UConfig( "admin", "passalg", "" )

   HixTU_Check( hCtx, cVal == "pbkdf2-hmac-sha256", ;
      "C01: admin.passalg sobrevive", "pbkdf2-hmac-sha256", cVal )

RETURN


STATIC PROCEDURE _C01_MemoryPassiter( hCtx, cFile )

   LOCAL nVal

   _C01_Build( cFile )
   nVal := UConfig( "admin", "passiter", 0 )

   HixTU_Check( hCtx, nVal == 600000, ;
      "C01: admin.passiter sobrevive", 600000, nVal )

RETURN


STATIC PROCEDURE _C01_MemorySalt( hCtx, cFile )

   LOCAL cVal

   _C01_Build( cFile )
   cVal := UConfig( "admin", "salt", "" )

   HixTU_Check( hCtx, ! Empty( cVal ), ;
      "C01: admin.salt sobrevive", "non-empty", cVal )

RETURN


// ============================================================
// Invariante disco: tras recarga, el fichero mantiene las claves.
// HIX_LoadConfig reescribe si el MD5 pre/post ValidConfig difiere;
// si ValidConfig las descarta, el fichero sale limpio sin ellas.
// ============================================================
STATIC PROCEDURE _C01_DiskPreserved( hCtx, cFile )

   LOCAL cRaw, lHasHash

   _C01_Build( cFile )

   // Releer el fichero físico (no la memoria)
   cRaw := hb_MemoRead( cFile )
   lHasHash := ( "passhash" $ cRaw )

   HixTU_Check( hCtx, lHasHash, ;
      "C01: passhash preservado en disco tras recarga", ;
      "passhash in file", iif( lHasHash, "present", "stripped" ) )

RETURN


// ============================================================
// Invariante: _HixAdminHasCredentials == .T. (via UConfig lookup
// equivalente al que hace la función interna).
// ============================================================
STATIC PROCEDURE _C01_HasCredentials( hCtx, cFile )

   LOCAL lHas

   _C01_Build( cFile )

   // Equivalente a _HixAdminHasCredentials() de hix_admin.prg:416-426
   lHas := ! Empty( UConfig( "admin", "user", "" ) ) .AND. ;
           ( ! Empty( UConfig( "admin", "passhash", "" ) ) .OR. ;
             ! Empty( UConfig( "admin", "password", "" ) ) )

   HixTU_Check( hCtx, lHas, ;
      "C01: _HixAdminHasCredentials tras recarga", .T., lHas )

RETURN


// ============================================================
// [C-01 segunda pasada] admin.allow_no_origin round-trip.
// Antes ValidConfig lo descartaba en memoria tras recarga: un
// SaveConfig posterior reescribía el fichero sin el flag y el
// guard same-origin volvía a estricto sin avisar.
// ============================================================
STATIC PROCEDURE _C01_AllowNoOrigin( hCtx, cFile )

   LOCAL hCfg, cRaw, lMem, lDisk

   hCfg := { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { ;
         "enabled"         => .T., ;
         "user"            => "admin", ;
         "secret"          => "0123456789abcdef0123456789abcdef", ;
         "passhash"        => "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface", ;
         "allow_no_origin" => .T. ;
      } ;
   }
   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cFile, .T. )

   lMem  := UConfig( "admin", "allow_no_origin", .F. )
   cRaw  := hb_MemoRead( cFile )
   lDisk := ( "allow_no_origin" $ cRaw )

   HixTU_Check( hCtx, lMem, ;
      "C01: admin.allow_no_origin sobrevive en memoria", .T., lMem )
   HixTU_Check( hCtx, lDisk, ;
      "C01: admin.allow_no_origin sobrevive en disco", ;
      "present", iif( lDisk, "present", "stripped" ) )

RETURN


// ============================================================
// [C-01 segunda pasada] admin.login_* round-trip.
// Verifica los tres parámetros del freno de login.
// ============================================================
STATIC PROCEDURE _C01_LoginParams( hCtx, cFile )

   LOCAL hCfg, nMax, nWin, nLock

   hCfg := { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { ;
         "enabled"            => .T., ;
         "user"               => "admin", ;
         "secret"             => "0123456789abcdef0123456789abcdef", ;
         "passhash"           => "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface", ;
         "login_max_attempts" => 3, ;
         "login_window_s"     => 60, ;
         "login_lockout_s"    => 1800 ;
      } ;
   }
   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cFile, .T. )

   nMax  := UConfig( "admin", "login_max_attempts", 0 )
   nWin  := UConfig( "admin", "login_window_s",     0 )
   nLock := UConfig( "admin", "login_lockout_s",    0 )

   HixTU_Check( hCtx, nMax  == 3,    "C01: login_max_attempts sobrevive",  3,    nMax  )
   HixTU_Check( hCtx, nWin  == 60,   "C01: login_window_s sobrevive",      60,   nWin  )
   HixTU_Check( hCtx, nLock == 1800, "C01: login_lockout_s sobrevive",     1800, nLock )

RETURN


// ============================================================
// [C-01 segunda pasada] Predicado half-baked:
// user/secret presentes pero sin passhash ni password → .T.
// ============================================================
STATIC PROCEDURE _C01_HalfBakedPredicate( hCtx, cFile )

   LOCAL hCfg, lHalf

   hCfg := { ;
      "server" => { "host" => "127.0.0.1", "port" => 9999 }, ;
      "app"    => { "env" => "prod" }, ;
      "admin"  => { ;
         "enabled" => .T., ;
         "user"    => "admin", ;
         "secret"  => "0123456789abcdef0123456789abcdef" ;
         /* passhash y password omitidos deliberadamente */ ;
      } ;
   }
   hb_MemoWrit( cFile, hb_jsonEncode( hCfg, .T. ) )
   HIX_LoadConfig( cFile, .T. )

   lHalf := HIX_AdminConfigIsHalfBaked()
   HixTU_Check( hCtx, lHalf, ;
      "C01: half-baked detectado (user+secret sin passhash)", .T., lHalf )

RETURN


// ============================================================
// [C-01 segunda pasada] Config limpia (admin completo) →
// half-baked debe ser .F.
// ============================================================
STATIC PROCEDURE _C01_HalfBakedClean( hCtx, cFile )

   LOCAL lHalf

   _C01_Build( cFile )   // monta hix.json con passhash
   lHalf := HIX_AdminConfigIsHalfBaked()

   HixTU_Check( hCtx, ! lHalf, ;
      "C01: config completa no es half-baked", .F., lHalf )

RETURN
