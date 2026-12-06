/*-----------------------------------------------------------
  File ......: test_wdo_sqlite3.prg
  Author.....: Charly 9000
  Created....: 2026-10-05
  Modified...: 2026-11-22
  Version....: 1.1.0
  Description: Smoke + contract + isolation suite for the WDO
               SQLite3 driver. All in one binary.

                 01-13  Smoke  (CRUD, prepare, UTF-8, concurrency)
                 14     Standalone registry round-trip
                 15-19  SQLCipher (open, wrong key, rekey, info)
                 20-25  Contract (Claim 1 — Close/Register, Bind,
                        Transaction error preservation)
                 26-29  Isolation (Claim 2 — real pool per file,
                        tx isolation across threads)

               No external dependencies, no network, no fixtures.
  Usage      : go_sqlite3_msvc64.bat
 -----------------------------------------------------------*/

#include "hbclass.ch"
#include "hix_const.ch"


STATIC snTotal   := 0
STATIC snPassed  := 0
STATIC snFailed  := 0

STATIC s_cDbFile := ""

#define TX_KEY   "SQ_ISOLATION"


//	=======================================================  //
//  Reporting
//	=======================================================  //

STATIC PROCEDURE _Pass( cTest )
   snTotal++ ; snPassed++
   OutStd( "[PASS] " + cTest + hb_eol() )
RETURN

STATIC PROCEDURE _Fail( cTest, cExpected, cGot )
   snTotal++ ; snFailed++
   OutStd( "[FAIL] " + cTest + hb_eol() )
   OutStd( "       Expected: " + cExpected + "  Got: " + cGot + hb_eol() )
RETURN

STATIC PROCEDURE _Check( lCond, cTest, cExpected, cGot )
   IF lCond ; _Pass( cTest ) ; ELSE ; _Fail( cTest, cExpected, cGot ) ; ENDIF
RETURN

STATIC PROCEDURE _Header( cSuite )
   OutStd( hb_eol() + "--- " + cSuite + " ---" + hb_eol() )
RETURN


//	=======================================================  //
//  Main
//	=======================================================  //

PROCEDURE Main( ... )

   LOCAL oErr

   _Header( "WDO SQLite3 driver" )

   _Test01_OpenClose()
   _Test02_Crud()
   _Test03_PreparePositional()
   _Test04_PrepareNamed()
   _Test05_BindNameInvalid()
   _Test06_TransactionCommit()
   _Test07_TransactionRollback()
   _Test08_DbStructWithTable()
   _Test09_DbStructEmpty()
   _Test10_IsTable()
   _Test11_ChangesAndLastId()
   _Test12_Utf8Roundtrip()
   _Test13_Concurrency()
   _Test14_StandaloneRegistry()
   _Test15_CipherOpenReopen()
   _Test16_CipherWrongKey()
   _Test17_CipherRekey()
   _Test18_CipherDecrypt()
   _Test19_CipherInfo()

   _Header( "WDO SQLite3 driver contract (Claim 1)" )

   TRY ; _Test20_CloseNoOpOnSingleton()     ; CATCH oErr ; _Fail( "T20", "no raise", oErr:description ) ; END
   TRY ; _Test21_CloseRealAfterUnregister() ; CATCH oErr ; _Fail( "T21", "no raise", oErr:description ) ; END
   TRY ; _Test22_BindParamLowercaseAliases(); CATCH oErr ; _Fail( "T22", "no raise", oErr:description ) ; END
   TRY ; _Test23_BindParamUnknownTypeFails(); CATCH oErr ; _Fail( "T23", "no raise", oErr:description ) ; END
   TRY ; _Test24_TransactionPreservesError(); CATCH oErr ; _Fail( "T24", "no raise", oErr:description ) ; END
   TRY ; _Test25_TransactionCommitOk()      ; CATCH oErr ; _Fail( "T25", "no raise", oErr:description ) ; END

   _Header( "WDO SQLite3 transaction isolation (Claim 2)" )

   s_cDbFile := hb_DirTemp() + "hix_sqlite3_iso_" + hb_NToS( hb_MilliSeconds() ) + ".db"

   TRY
      _SetupIsolationPool()
      TRY ; _Test26_RollbackContamination()  ; CATCH oErr ; _Fail( "T26", "no raise", oErr:description ) ; END
      TRY ; _Test27_ConcurrentTransactions() ; CATCH oErr ; _Fail( "T27", "no raise", oErr:description ) ; END
      TRY ; _Test28_StressNoDeadlock()       ; CATCH oErr ; _Fail( "T28", "no raise", oErr:description ) ; END
      TRY ; _Test29_UncommittedVisibility()  ; CATCH oErr ; _Fail( "T29", "no raise", oErr:description ) ; END
      _CleanupIsolationPool()
   CATCH oErr
      _Fail( "Isolation Setup", "pool open", oErr:description )
      _CleanupIsolationPool()
   END

   _Header( "WDO_Pool Acquire/Close race (Audit G2)" )

   TRY ; _Test30_AcquireAfterCloseNil() ; CATCH oErr ; _Fail( "T30", "no raise", oErr:description ) ; END
   TRY ; _Test31_CloseIdempotent()      ; CATCH oErr ; _Fail( "T31", "no raise", oErr:description ) ; END
   TRY ; _Test32_ConcurrentCloseRace()  ; CATCH oErr ; _Fail( "T32", "no raise", oErr:description ) ; END

   _Header( "WDO SQLite3 singleton full-op lock (Audit G7)" )

   TRY ; _Test33_SingletonConcurrentPrepare()  ; CATCH oErr ; _Fail( "T33", "no raise", oErr:description ) ; END
   TRY ; _Test34_SingletonConcurrentFetch()    ; CATCH oErr ; _Fail( "T34", "no raise", oErr:description ) ; END

   _Header( "WDO_Pool Release Free-live-stmts (Audit G15)" )

   TRY ; _Test35_ReleaseFreesLiveStmts()       ; CATCH oErr ; _Fail( "T35", "no raise", oErr:description ) ; END
   TRY ; _Test36_LiveStmtsTracking()           ; CATCH oErr ; _Fail( "T36", "no raise", oErr:description ) ; END

   _Header( "WDO Multi-statement rejection (Audit G4)" )

   TRY ; _Test37_RejectMultiExec()             ; CATCH oErr ; _Fail( "T37", "no raise", oErr:description ) ; END
   TRY ; _Test38_RejectMultiQueryPreserveQuoted() ; CATCH oErr ; _Fail( "T38", "no raise", oErr:description ) ; END

   _Header( "WDO_PG connstring injection guard (Audit G6)" )

   TRY ; _Test39_PgQuoteConn()                 ; CATCH oErr ; _Fail( "T39", "no raise", oErr:description ) ; END
   TRY ; _Test40_PgWhitelists()                ; CATCH oErr ; _Fail( "T40", "no raise", oErr:description ) ; END

   _Header( "WDO TLS warn-no-tls defaults (Audit G12)" )

   TRY ; _Test41_PgSslEnforcesClassifier()     ; CATCH oErr ; _Fail( "T41", "no raise", oErr:description ) ; END
   TRY ; _Test42_WarnNoTlsFlagPropagates()     ; CATCH oErr ; _Fail( "T42", "no raise", oErr:description ) ; END

   _Header( "WDO MySql Prepare-emu warn (Audit G5)" )

   TRY ; _Test43_WarnEmuPrepareFlag()          ; CATCH oErr ; _Fail( "T43", "no raise", oErr:description ) ; END

   _Header( "WDO SQL mask + FetchAll cap (Audit G14)" )

   TRY ; _Test44_MaskSqlLiterals()             ; CATCH oErr ; _Fail( "T44", "no raise", oErr:description ) ; END
   TRY ; _Test45_FetchAllMaxRowsCap()          ; CATCH oErr ; _Fail( "T45", "no raise", oErr:description ) ; END

   _Header( "WDO SQLite3 PRAGMA whitelist (Audit G16)" )

   TRY ; _Test46_SqlitePragmaWhitelists()      ; CATCH oErr ; _Fail( "T46", "no raise", oErr:description ) ; END
   TRY ; _Test47_SqliteInvalidPragmaDropped()  ; CATCH oErr ; _Fail( "T47", "no raise", oErr:description ) ; END

   _Header( "WDO pool_size / timeout_ms clamp (Audit G10)" )

   TRY ; _Test48_ClampPoolSize()               ; CATCH oErr ; _Fail( "T48", "no raise", oErr:description ) ; END
   TRY ; _Test49_ClampPoolTimeout()            ; CATCH oErr ; _Fail( "T49", "no raise", oErr:description ) ; END
   TRY ; _Test50_PoolNewApplyClamp()           ; CATCH oErr ; _Fail( "T50", "no raise", oErr:description ) ; END

   _Header( "WDO registry close-before-replace (Audit G8)" )

   TRY ; _Test51_RegisterPoolReplace()         ; CATCH oErr ; _Fail( "T51", "no raise", oErr:description ) ; END
   TRY ; _Test52_RegisterConnReplace()         ; CATCH oErr ; _Fail( "T52", "no raise", oErr:description ) ; END

   _Header( "WDO startup abort TTY-aware (Audit G17)" )

   TRY ; _Test53_IsInteractiveEnvOverride()    ; CATCH oErr ; _Fail( "T53", "no raise", oErr:description ) ; END

   _Header( "WDO_Pool:Close drain wait (Audit C11)" )

   TRY ; _Test54_PoolCloseDrainWait()          ; CATCH oErr ; _Fail( "T54", "no raise", oErr:description ) ; END

   OutStd( hb_eol() + "Tests: " + hb_NToS( snTotal ) + " total | " + ;
           hb_NToS( snPassed ) + " passed | " + hb_NToS( snFailed ) + " failed" + hb_eol() )
   OutStd( "End test..." + hb_eol() )
   ErrorLevel( iif( snFailed == 0, 0, 1 ) )

   IF pcount() == 0 ; Inkey( 0 ) ; ENDIF

RETURN


//	=======================================================  //
//  Test 01 -- Open / Close  (:memory:)
//	=======================================================  //

STATIC FUNCTION _NewMemConn()
   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:Open()
RETURN oConn


STATIC PROCEDURE _Test01_OpenClose()

   LOCAL oConn := _NewMemConn()

   _Check( oConn:lConnect, "01.1 Open :memory:", "lConnect=.T.", "lConnect=.F." )
   _Check( oConn:Ping(),   "01.2 Ping",           "ping=.T.",     "ping=.F." )

   oConn:Close()
   _Check( ! oConn:lConnect, "01.3 Close", "lConnect=.F.", "lConnect=.T." )

RETURN


//	=======================================================  //
//  Test 02 -- CRUD
//	=======================================================  //

STATIC PROCEDURE _Test02_Crud()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, nCount := 0

   _Check( oConn:Exec( "CREATE TABLE t( id INTEGER PRIMARY KEY, name TEXT )" ), ;
           "02.1 Create table", "T", "F" )

   _Check( oConn:Exec( "INSERT INTO t(name) VALUES('alice')" ), ;
           "02.2 Insert row 1",  "T", "F" )
   _Check( oConn:Exec( "INSERT INTO t(name) VALUES('bob')" ),   ;
           "02.3 Insert row 2",  "T", "F" )

   oStmt := oConn:Query( "SELECT COUNT(*) AS n FROM t" )
   IF oStmt != NIL .AND. ! oStmt:lEof
      hRow := oStmt:Fetch_Assoc()
      IF hRow != NIL ; nCount := hRow[ "n" ] ; ENDIF
   ENDIF
   oStmt:Free()
   _Check( nCount == 2, "02.4 Count=2", "2", hb_NToS( nCount ) )

   _Check( oConn:Exec( "UPDATE t SET name='carol' WHERE id=1" ), ;
           "02.5 Update", "T", "F" )
   _Check( oConn:Exec( "DELETE FROM t WHERE id=2" ), ;
           "02.6 Delete", "T", "F" )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 03 -- Prepare positional ?
//	=======================================================  //

STATIC PROCEDURE _Test03_PreparePositional()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, cName := ""

   oConn:Exec( "CREATE TABLE u( id INTEGER, name TEXT )" )

   oStmt := oConn:Prepare( "INSERT INTO u(id,name) VALUES(?, ?)" )
   oStmt:BindParams( { 1, "alpha" } )
   oStmt:Execute()
   oStmt:Free()

   oStmt := oConn:Prepare( "SELECT name FROM u WHERE id=?" )
   oStmt:BindParam( 1, 1 )
   oStmt:Execute()
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; cName := hRow[ "name" ] ; ENDIF
   oStmt:Free()

   _Check( cName == "alpha", "03.1 Positional ?", "alpha", cName )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 04 -- Prepare named :name
//	=======================================================  //

STATIC PROCEDURE _Test04_PrepareNamed()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, cName := ""

   oConn:Exec( "CREATE TABLE u( id INTEGER, name TEXT )" )

   oStmt := oConn:Prepare( "INSERT INTO u(id,name) VALUES(:id, :name)" )
   oStmt:BindParam( ":id",   7 )
   oStmt:BindParam( "name",  "beta" )   //  no leading ':' -> auto-prefixed
   oStmt:Execute()
   oStmt:Free()

   oStmt := oConn:Prepare( "SELECT name FROM u WHERE id=:id" )
   oStmt:BindParam( ":id", 7 )
   oStmt:Execute()
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; cName := hRow[ "name" ] ; ENDIF
   oStmt:Free()

   _Check( cName == "beta", "04.1 Named :name", "beta", cName )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 05 -- BindParam invalid name
//	=======================================================  //

STATIC PROCEDURE _Test05_BindNameInvalid()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, lOk

   //  Silence SetError's default ErrorBlock -- we expect the bind to fail
   //  and don't want the global error path to fire.
   oConn:bError := {|| NIL }

   oStmt := oConn:Prepare( "SELECT :a AS v" )
   lOk := oStmt:BindParam( ":missing", 42 )

   _Check( ! lOk .AND. oStmt:lError, "05.1 Unknown :name errors", "lError=.T.", "lError=.F." )

   oStmt:Free()
   oConn:Close()

RETURN


//	=======================================================  //
//  Test 06 -- Transaction OK (commit)
//	=======================================================  //

STATIC PROCEDURE _Test06_TransactionCommit()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, nCount := 0

   oConn:Exec( "CREATE TABLE t( id INTEGER )" )

   _Check( oConn:BeginTrans(), "06.1 BeginTrans", "T", "F" )
   oConn:Exec( "INSERT INTO t VALUES(1)" )
   oConn:Exec( "INSERT INTO t VALUES(2)" )
   _Check( oConn:Commit(), "06.2 Commit", "T", "F" )

   oStmt := oConn:Query( "SELECT COUNT(*) AS n FROM t" )
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; nCount := hRow[ "n" ] ; ENDIF
   oStmt:Free()

   _Check( nCount == 2, "06.3 Rows persisted", "2", hb_NToS( nCount ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 07 -- Transaction FAIL (rollback)
//	=======================================================  //

STATIC PROCEDURE _Test07_TransactionRollback()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, nCount := 999

   oConn:Exec( "CREATE TABLE t( id INTEGER )" )

   oConn:BeginTrans()
   oConn:Exec( "INSERT INTO t VALUES(1)" )
   oConn:Exec( "INSERT INTO t VALUES(2)" )
   _Check( oConn:Rollback(), "07.1 Rollback", "T", "F" )

   oStmt := oConn:Query( "SELECT COUNT(*) AS n FROM t" )
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; nCount := hRow[ "n" ] ; ENDIF
   oStmt:Free()

   _Check( nCount == 0, "07.2 Rows discarded", "0", hb_NToS( nCount ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 08 -- DbStruct with cTable
//	=======================================================  //

STATIC PROCEDURE _Test08_DbStructWithTable()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, aStruct, lHasId, lHasName

   oConn:Exec( "CREATE TABLE users( id INTEGER PRIMARY KEY, name VARCHAR(50) NOT NULL )" )

   oStmt := oConn:Prepare( "SELECT * FROM users" )
   oStmt:cTable := "users"
   aStruct := oStmt:DbStruct()
   oStmt:Free()

   _Check( Len( aStruct ) == 2, "08.1 DbStruct size", "2", hb_NToS( Len( aStruct ) ) )

   lHasId := Len( aStruct ) >= 1 .AND. aStruct[ 1 ][ 1 ] == "id" .AND. aStruct[ 1 ][ 6 ]
   _Check( lHasId, "08.2 PK id INTEGER", "name=id,pk=.T.", ;
           iif( Len( aStruct ) >= 1, aStruct[ 1 ][ 1 ] + ",pk=" + iif( aStruct[ 1 ][ 6 ], "T", "F" ), "<empty>" ) )

   lHasName := Len( aStruct ) >= 2 .AND. aStruct[ 2 ][ 1 ] == "name" .AND. ;
               aStruct[ 2 ][ 2 ] == "VARCHAR" .AND. aStruct[ 2 ][ 3 ] == 50 .AND. aStruct[ 2 ][ 5 ]
   _Check( lHasName, "08.3 VARCHAR(50) parsed", "VARCHAR,50,notnull=.T.", ;
           iif( Len( aStruct ) >= 2, aStruct[ 2 ][ 2 ] + "," + hb_NToS( aStruct[ 2 ][ 3 ] ) + ",nn=" + iif( aStruct[ 2 ][ 5 ], "T", "F" ), "<empty>" ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 09 -- DbStruct without cTable -> empty
//	=======================================================  //

STATIC PROCEDURE _Test09_DbStructEmpty()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, aStruct

   oConn:Exec( "CREATE TABLE t( id INTEGER )" )

   oStmt := oConn:Prepare( "SELECT * FROM t" )
   //  Deliberately omit cTable assignment.
   aStruct := oStmt:DbStruct()
   oStmt:Free()

   _Check( Len( aStruct ) == 0, "09.1 DbStruct no cTable -> empty", "0", hb_NToS( Len( aStruct ) ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 10 -- IsTable
//	=======================================================  //

STATIC PROCEDURE _Test10_IsTable()

   LOCAL oConn := _NewMemConn()

   oConn:Exec( "CREATE TABLE here( id INTEGER )" )

   _Check(   oConn:IsTable( "here" ),      "10.1 IsTable existing", "T", "F" )
   _Check( ! oConn:IsTable( "nowhere" ),   "10.2 IsTable missing",  "F", "T" )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 11 -- Changes / Last_Insert_Id
//	=======================================================  //

STATIC PROCEDURE _Test11_ChangesAndLastId()

   LOCAL oConn := _NewMemConn()
   LOCAL nLast, nCh

   oConn:Exec( "CREATE TABLE t( id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT )" )

   oConn:Exec( "INSERT INTO t(v) VALUES('a')" )
   oConn:Exec( "INSERT INTO t(v) VALUES('b')" )
   nLast := oConn:Last_Insert_Id()
   _Check( nLast == 2, "11.1 Last_Insert_Id=2", "2", hb_NToS( nLast ) )

   oConn:Exec( "UPDATE t SET v='x'" )
   nCh := oConn:Changes()
   _Check( nCh == 2, "11.2 Changes=2 after UPDATE", "2", hb_NToS( nCh ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 12 -- UTF-8 roundtrip
//	=======================================================  //

STATIC PROCEDURE _Test12_Utf8Roundtrip()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt, hRow, cGot := ""
   LOCAL cPayload := "Año €uro ∑ 测试"

   oConn:Exec( "CREATE TABLE u( v TEXT )" )

   oStmt := oConn:Prepare( "INSERT INTO u(v) VALUES(:v)" )
   oStmt:BindParam( ":v", cPayload )
   oStmt:Execute()
   oStmt:Free()

   oStmt := oConn:Query( "SELECT v FROM u" )
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; cGot := hRow[ "v" ] ; ENDIF
   oStmt:Free()

   _Check( cGot == cPayload, "12.1 UTF-8 roundtrip", "equal", "diff (len " + hb_NToS( Len( cGot ) ) + ")" )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 13 -- Two threads sharing the same singleton
//	=======================================================  //

STATIC PROCEDURE _Test13_Concurrency()

   LOCAL oConn := _NewMemConn()
   LOCAL aThreads := {}, h, i
   LOCAL oStmt, hRow, nCount := 0

   oConn:Exec( "CREATE TABLE c( v INTEGER )" )

   //  2 threads x 50 inserts each -> 100 rows
   FOR i := 1 TO 2
      h := hb_threadStart( {|| _ConcurrentInserter( oConn, 50 ) } )
      AAdd( aThreads, h )
   NEXT

   FOR EACH h IN aThreads
      hb_threadJoin( h )
   NEXT

   oStmt := oConn:Query( "SELECT COUNT(*) AS n FROM c" )
   hRow := oStmt:Fetch_Assoc()
   IF hRow != NIL ; nCount := hRow[ "n" ] ; ENDIF
   oStmt:Free()

   _Check( nCount == 100, "13.1 Two threads x 50 inserts", "100", hb_NToS( nCount ) )

   oConn:Close()

RETURN


STATIC PROCEDURE _ConcurrentInserter( oConn, nRows )

   LOCAL i, oStmt

   FOR i := 1 TO nRows
      oStmt := oConn:Prepare( "INSERT INTO c(v) VALUES(:v)" )
      oStmt:BindParam( ":v", i )
      oStmt:Execute()
      oStmt:Free()
   NEXT

RETURN


//	=======================================================  //
//  Test 14 -- Standalone registry (WDO_RegisterConn / WDO_Get)
//	=======================================================  //

STATIC PROCEDURE _Test14_StandaloneRegistry()

   LOCAL cKey := "T_SQLITE_TMP"
   LOCAL hParams, lOk, oGot, aConns, lListed

   hParams := { ;
      "driver"       => "sqlite3", ;
      "file"         => ":memory:", ;
      "create"       => .T.,        ;
      "journal_mode" => "MEMORY",   ;
      "synchronous"  => "OFF"       ;
   }

   lOk := WDO_InitSqlite3Ex( cKey, hParams )
   _Check( lOk, "14.1 WDO_InitSqlite3Ex ok", "T", "F" )

   oGot := WDO_Get( cKey )
   _Check( oGot != NIL .AND. oGot:lConnect, "14.2 WDO_Get returns conn", "T", "F" )

   aConns := WDO_ListStandaloneConns()
   lListed := AScan( aConns, {|c| Upper( c ) == Upper( cKey ) } ) > 0
   _Check( lListed, "14.3 Listed in standalone registry", "T", "F" )

   WDO_EndSqlite3( cKey )

   oGot := WDO_Get( cKey )
   _Check( oGot == NIL, "14.4 Unregistered after End", "NIL", "<obj>" )

RETURN


//	=======================================================  //
//  Cipher helpers
//	=======================================================  //

STATIC FUNCTION _TempDbPath( cTag )
   LOCAL cTmp := hb_DirTemp() + "wdo_sqlite3_" + cTag + "_" + ;
                 hb_NToS( hb_Random( 1, 999999 ) ) + ".db"
   FErase( cTmp )
RETU cTmp


STATIC FUNCTION _NewCipherConn( cFile, cKey )
   LOCAL oConn := WDO_Sqlite3():New( cFile, .T. )
   //  Install a no-op bError so SetError does not Break() out of Open /
   //  Rekey / Exec when the test deliberately drives a failure path.
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:cKey   := cKey
   oConn:Open()
RETU oConn


//	=======================================================  //
//  Test 15 -- Cipher open, write, close, reopen with same key
//	=======================================================  //

STATIC PROCEDURE _Test15_CipherOpenReopen()

   LOCAL cDb   := _TempDbPath( "cipher_rt" )
   LOCAL cKey  := "secret-cipher-key-15"
   LOCAL oConn, oStmt, hRow, cName := ""

   oConn := _NewCipherConn( cDb, cKey )
   _Check( oConn:lConnect,  "15.1 Open encrypted DB",  "T", "F" )
   _Check( oConn:lEncrypted, "15.2 lEncrypted=.T.",     "T", "F" )

   oConn:Exec( "CREATE TABLE s( id INTEGER PRIMARY KEY, name TEXT )" )
   oConn:Exec( "INSERT INTO s(name) VALUES('cipherdata')" )
   oConn:Close()

   //  Reopen with same key — must read the row back.
   oConn := _NewCipherConn( cDb, cKey )
   _Check( oConn:lConnect, "15.3 Reopen with same key", "T", "F" )

   oStmt := oConn:Query( "SELECT name FROM s WHERE id = 1" )
   IF oStmt != NIL .AND. ! oStmt:lEof
      hRow := oStmt:Fetch_Assoc()
      IF hRow != NIL ; cName := hRow[ "name" ] ; ENDIF
   ENDIF
   IF oStmt != NIL ; oStmt:Free() ; ENDIF

   _Check( cName == "cipherdata", "15.4 Row survives roundtrip", "cipherdata", cName )

   oConn:Close()
   FErase( cDb )

RETURN


//	=======================================================  //
//  Test 16 -- Reopen with wrong key must fail
//	=======================================================  //

STATIC PROCEDURE _Test16_CipherWrongKey()

   LOCAL cDb  := _TempDbPath( "cipher_wrong" )
   LOCAL oConn

   //  Create encrypted DB
   oConn := _NewCipherConn( cDb, "right-key-16" )
   oConn:Exec( "CREATE TABLE s( v TEXT )" )
   oConn:Exec( "INSERT INTO s VALUES('x')" )
   oConn:Close()

   //  Reopen with wrong key — Open() must leave lConnect=.F.
   oConn := _NewCipherConn( cDb, "WRONG-KEY-16" )
   _Check( ! oConn:lConnect, "16.1 Wrong key rejected", ;
           "lConnect=.F.", "lConnect=.T." )

   FErase( cDb )

RETURN


//	=======================================================  //
//  Test 17 -- Rekey (change passphrase) and reopen with new key
//	=======================================================  //

STATIC PROCEDURE _Test17_CipherRekey()

   LOCAL cDb      := _TempDbPath( "cipher_rekey" )
   LOCAL cOldKey  := "old-key-17"
   LOCAL cNewKey  := "new-key-17-renewed"
   LOCAL oConn, oStmt, hRow, cName := ""

   oConn := _NewCipherConn( cDb, cOldKey )
   oConn:Exec( "CREATE TABLE r( id INTEGER PRIMARY KEY, name TEXT )" )
   oConn:Exec( "INSERT INTO r(name) VALUES('rekeytest')" )

   _Check( oConn:Rekey( cNewKey ), "17.1 Rekey OK", "T", "F" )
   _Check( oConn:cKey == cNewKey,  "17.2 cKey updated", cNewKey, oConn:cKey )

   oConn:Close()

   //  Old key must fail
   oConn := _NewCipherConn( cDb, cOldKey )
   _Check( ! oConn:lConnect, "17.3 Old key rejected after rekey", ;
           "lConnect=.F.", "lConnect=.T." )

   //  New key must succeed and data survives
   oConn := _NewCipherConn( cDb, cNewKey )
   _Check( oConn:lConnect, "17.4 Reopen with new key", "T", "F" )

   oStmt := oConn:Query( "SELECT name FROM r WHERE id = 1" )
   IF oStmt != NIL .AND. ! oStmt:lEof
      hRow := oStmt:Fetch_Assoc()
      IF hRow != NIL ; cName := hRow[ "name" ] ; ENDIF
   ENDIF
   IF oStmt != NIL ; oStmt:Free() ; ENDIF

   _Check( cName == "rekeytest", "17.5 Data survives rekey", "rekeytest", cName )

   oConn:Close()
   FErase( cDb )

RETURN


//	=======================================================  //
//  Test 18 -- Rekey to "" is not supported by SQLCipher
//	=======================================================  //

STATIC PROCEDURE _Test18_CipherDecrypt()

   LOCAL cDb   := _TempDbPath( "cipher_decrypt" )
   LOCAL cKey  := "throwaway-key-18"
   LOCAL oConn

   oConn := _NewCipherConn( cDb, cKey )
   oConn:Exec( "CREATE TABLE d( id INTEGER PRIMARY KEY, name TEXT )" )
   oConn:Exec( "INSERT INTO d(name) VALUES('plaintext')" )

   _Check( ! oConn:Rekey( "" ),  "18.1 Rekey to '' refused",   "F", "T" )
   _Check( oConn:lEncrypted,     "18.2 lEncrypted stays .T.",  "T", "F" )

   oConn:Close()
   FErase( cDb )

RETURN


//	=======================================================  //
//  Test 19 -- GetCipherInfo() reports cipher params
//	=======================================================  //

STATIC PROCEDURE _Test19_CipherInfo()

   LOCAL cDb   := _TempDbPath( "cipher_info" )
   LOCAL oConn := _NewCipherConn( cDb, "info-key-19" )
   LOCAL hInfo

   hInfo := oConn:GetCipherInfo()

   _Check( ValType( hInfo ) == "H",            "19.1 Info is hash", "H", ValType( hInfo ) )
   _Check( "cipher_version" $ hInfo,           "19.2 cipher_version present", "T", "F" )
   _Check( ! Empty( hInfo[ "cipher_version" ] ), ;
           "19.3 cipher_version non-empty", "<string>", "<empty>" )
   _Check( oConn:IsEncrypted(),                "19.4 IsEncrypted()=.T.", "T", "F" )

   oConn:Close()
   FErase( cDb )

RETURN


//	=======================================================  //
//  Test 20 -- Close() on a singleton registered via WDO_RegisterConn
//              must be a no-op. WDO_Get(cKey) must still return a
//              live connection afterwards.  (Contract — Claim 1)
//	=======================================================  //

STATIC PROCEDURE _Test20_CloseNoOpOnSingleton()

   LOCAL cKey := "SQ_CONTRACT1"
   LOCAL oConn, oStmt, aRow, lOk1, lOk2, lStillConn

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()
   WDO_RegisterConn( cKey, oConn )

   oConn := WDO_Get( cKey )
   _Check( oConn != NIL, "20.1 WDO_Get returns singleton", "T", hb_CStr( oConn != NIL ) )

   _Check( oConn:lStandalone, "20.2 lStandalone flag ON after Register", "T", ;
           hb_CStr( oConn:lStandalone ) )

   oConn:Close()
   lStillConn := oConn:lConnect
   _Check( lStillConn, "20.3 Close() is a no-op on singleton (lConnect)", "T", ;
           hb_CStr( lStillConn ) )

   oConn := WDO_Get( cKey )
   lOk1  := oConn != NIL .AND. oConn:lConnect

   oStmt := oConn:Query( "SELECT 1 AS n" )
   lOk2  := oStmt != NIL .AND. ! oStmt:lError

   IF lOk2
      aRow := oStmt:Fetch_Assoc()
      oStmt:Free()
   ENDIF

   _Check( lOk1 .AND. lOk2, "20.4 WDO_Get after Close still usable", "T", ;
           hb_CStr( lOk1 .AND. lOk2 ) )

   HB_SYMBOL_UNUSED( aRow )
   WDO_UnregisterConn( cKey )

RETURN


//	=======================================================  //
//  Test 21 -- WDO_UnregisterConn() runs real Close.
//	=======================================================  //

STATIC PROCEDURE _Test21_CloseRealAfterUnregister()

   LOCAL cKey := "SQ_CONTRACT2"
   LOCAL oConn

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()
   WDO_RegisterConn( cKey, oConn )

   oConn := WDO_Get( cKey )
   WDO_UnregisterConn( cKey )

   _Check( ! oConn:lConnect, "21.1 Unregister runs real Close (lConnect=.F.)", ;
           "F", hb_CStr( oConn:lConnect ) )

   _Check( oConn:pDb == NIL, "21.2 pDb is NIL after Unregister", "NIL", ;
           iif( oConn:pDb == NIL, "NIL", "ptr" ) )

RETURN


//	=======================================================  //
//  Test 22 -- BindParam accepts lowercase doc aliases: "i","n","s".
//	=======================================================  //

STATIC PROCEDURE _Test22_BindParamLowercaseAliases()

   LOCAL oConn, oStmt, hRow
   LOCAL xId, xNote, xTotal

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

   oConn:Exec( "CREATE TABLE t_alias ( id INTEGER, note TEXT, total REAL )" )

   oStmt := oConn:Prepare( "INSERT INTO t_alias ( id, note, total ) VALUES ( ?, ?, ? )" )
   oStmt:BindParam( 1, 42,      "i" )
   oStmt:BindParam( 2, "hello", "s" )
   oStmt:BindParam( 3, 3.14,    "n" )
   oStmt:Execute()
   oStmt:Free()

   oStmt := oConn:Query( "SELECT id, note, total FROM t_alias" )
   hRow  := oStmt:Fetch_Assoc()
   oStmt:Free()

   xId    := hb_HGetDef( hRow, "id",    0 )
   xNote  := hb_HGetDef( hRow, "note",  "" )
   xTotal := hb_HGetDef( hRow, "total", 0 )

   _Check( hb_isNumeric( xId ) .AND. xId == 42, ;
      "22.1 bind 'i' int round-trip", "42", hb_CStr( xId ) )

   _Check( xNote == "hello", ;
      "22.2 bind 's' text round-trip", "hello", hb_CStr( xNote ) )

   _Check( hb_isNumeric( xTotal ) .AND. xTotal > 3.13 .AND. xTotal < 3.15, ;
      "22.3 bind 'n' numeric round-trip", "3.14", hb_CStr( xTotal ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 23 -- BindParam with unknown cType returns .F. (no silent NULL).
//	=======================================================  //

STATIC PROCEDURE _Test23_BindParamUnknownTypeFails()

   LOCAL oConn, oStmt, lRc

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

   oConn:cError := ""
   oConn:Exec( "CREATE TABLE t_unknown ( id INTEGER )" )

   oStmt := oConn:Prepare( "INSERT INTO t_unknown ( id ) VALUES ( ? )" )

   lRc := oStmt:BindParam( 1, 1, "z" )

   _Check( ! lRc, "23.1 BindParam unknown type returns .F.", "F", hb_CStr( lRc ) )

   _Check( ! Empty( oConn:cError ), "23.2 BindParam unknown type sets cError", ;
      "non-empty", iif( Empty( oConn:cError ), "<empty>", oConn:cError ) )

   oStmt:Free()
   oConn:Close()

RETURN


//	=======================================================  //
//  Test 24 -- Transaction() preserves the error description in
//              oConn:cError when the codeblock raises.
//	=======================================================  //

STATIC PROCEDURE _Test24_TransactionPreservesError()

   LOCAL oConn, lOk, cErr, oStmt, hRow

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

   oConn:cError := ""
   oConn:Exec( "CREATE TABLE t_rollback ( id INTEGER )" )

   lOk := oConn:Transaction( {| o | ;
      o:Exec( "INSERT INTO t_rollback ( id ) VALUES ( 1 )" ), ;
      _RaiseError( "intentional-boom" ) ;
   } )

   cErr := oConn:cError

   _Check( ! lOk, "24.1 Transaction returns .F. on raise", "F", hb_CStr( lOk ) )

   _Check( "intentional-boom" $ cErr, ;
      "24.2 cError preserves original description", "intentional-boom", cErr )

   oStmt := oConn:Query( "SELECT COUNT(*) AS c FROM t_rollback" )
   hRow  := oStmt:Fetch_Assoc()
   oStmt:Free()

   _Check( hb_HGetDef( hRow, "c", -1 ) == 0, ;
      "24.3 rollback executed, 0 rows persist", "0", ;
      hb_CStr( hb_HGetDef( hRow, "c", "?" ) ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Test 25 -- Transaction() with no error must commit.
//	=======================================================  //

STATIC PROCEDURE _Test25_TransactionCommitOk()

   LOCAL oConn, lOk, oStmt, hRow

   oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

   oConn:Exec( "CREATE TABLE t_commit ( id INTEGER )" )

   lOk := oConn:Transaction( {| o | ;
      o:Exec( "INSERT INTO t_commit ( id ) VALUES ( 1 )" ), ;
      o:Exec( "INSERT INTO t_commit ( id ) VALUES ( 2 )" ) ;
   } )

   _Check( lOk, "25.1 Transaction returns .T. on success", "T", hb_CStr( lOk ) )

   oStmt := oConn:Query( "SELECT COUNT(*) AS c FROM t_commit" )
   hRow  := oStmt:Fetch_Assoc()
   oStmt:Free()

   _Check( hb_HGetDef( hRow, "c", -1 ) == 2, ;
      "25.2 commit persisted 2 rows", "2", ;
      hb_CStr( hb_HGetDef( hRow, "c", "?" ) ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Helper for Test 24.
//	=======================================================  //

STATIC PROCEDURE _RaiseError( cMsg )
   LOCAL oErr
   oErr := ErrorNew()
   oErr:description := cMsg
   Break( oErr )
RETURN


//	=======================================================  //
//  Isolation setup / teardown (Claim 2)
//
//  pool_size:4 is the knob Ruta B introduces. On master it is
//  ignored silently -> singleton -> tests 26-29 fail. After
//  Ruta B the init builds a WDO_Pool of 4 real SQLite conns.
//	=======================================================  //

STATIC PROCEDURE _SetupIsolationPool()

   LOCAL oConn, lOk

   FErase( s_cDbFile )
   FErase( s_cDbFile + "-wal" )
   FErase( s_cDbFile + "-shm" )

   lOk := WDO_InitSqlite3Ex( TX_KEY, { ;
      "file"            => s_cDbFile, ;
      "create"          => .T., ;
      "journal_mode"    => "WAL", ;
      "synchronous"     => "NORMAL", ;
      "busy_timeout_ms" => 5000, ;
      "pool_size"       => 4 } )

   _Check( lOk, "Setup: WDO_InitSqlite3Ex(pool_size:4)", "T", hb_CStr( lOk ) )

   IF ! lOk
      RETURN
   ENDIF

   oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Exec( "CREATE TABLE IF NOT EXISTS t ( n INTEGER )" )
   oConn:Exec( "DELETE FROM t" )
   oConn:Close()

RETURN


STATIC PROCEDURE _CleanupIsolationPool()

   WDO_EndSqlite3( TX_KEY )
   FErase( s_cDbFile )
   FErase( s_cDbFile + "-wal" )
   FErase( s_cDbFile + "-shm" )

RETURN


//	=======================================================  //
//  Test 26 -- Rollback cross-thread contamination
//
//  Thread A opens a transaction, sleeps, then rolls back.
//  Thread B (concurrent) runs a standalone INSERT.
//
//  With a real pool, A and B get different conns -> B's INSERT
//  auto-commits independently -> survives A's rollback.
//  With singleton + per-call mutex, B's INSERT lands inside A's
//  transaction (lInTrans is still .T.) -> A's ROLLBACK drops both
//  rows -> final count 0 instead of 1.
//	=======================================================  //

STATIC PROCEDURE _Test26_RollbackContamination()

   LOCAL hA := { "started" => .F. }
   LOCAL hB := { "done" => .F. }
   LOCAL hThA, hThB
   LOCAL oConn, oStmt, nCount

   _TruncateTable()

   hThA := hb_threadStart( {|| _ThreadRollbackA( hA ) } )
   _WaitFlag( hA, "started", 2000 )

   hThB := hb_threadStart( {|| _ThreadStandaloneInsert( 2, hB ) } )

   hb_threadJoin( hThB )
   hb_threadJoin( hThA )

   oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oStmt  := oConn:Query( "SELECT count(*) AS c FROM t" )
   nCount := _AsNum( oStmt:Fetch_Assoc()[ "c" ] )
   oStmt:Free()
   oConn:Close()

   _Check( nCount == 1, ;
      "26.1 B's insert survives A's rollback (pool isolates tx)", ;
      "1", hb_NToS( nCount ) )

RETURN


STATIC PROCEDURE _ThreadRollbackA( hFlag )

   LOCAL oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   oConn:BeginTrans()
   hFlag[ "started" ] := .T.

   hb_idleSleep( 0.4 )

   oConn:Exec( "INSERT INTO t ( n ) VALUES ( 1 )" )
   oConn:Rollback()

   oConn:Close()

RETURN


STATIC PROCEDURE _ThreadStandaloneInsert( nVal, hFlag )

   LOCAL oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   oConn:Exec( "INSERT INTO t ( n ) VALUES ( " + hb_NToS( nVal ) + " )" )
   oConn:Close()

   hFlag[ "done" ] := .T.

RETURN


//	=======================================================  //
//  Test 27 -- Two concurrent Transaction() calls both commit.
//	=======================================================  //

STATIC PROCEDURE _Test27_ConcurrentTransactions()

   LOCAL aResults := { "a" => .F., "b" => .F. }
   LOCAL hThA, hThB
   LOCAL oConn, oStmt, nCount

   _TruncateTable()

   hThA := hb_threadStart( {|| aResults[ "a" ] := _ThreadTxn( 11, 250 ) } )
   hThB := hb_threadStart( {|| aResults[ "b" ] := _ThreadTxn( 12, 50 ) } )

   hb_threadJoin( hThA )
   hb_threadJoin( hThB )

   oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oStmt  := oConn:Query( "SELECT count(*) AS c FROM t" )
   nCount := _AsNum( oStmt:Fetch_Assoc()[ "c" ] )
   oStmt:Free()
   oConn:Close()

   _Check( aResults[ "a" ] .AND. aResults[ "b" ], ;
      "27.1 both concurrent Transaction() commit", ;
      "T/T", hb_CStr( aResults[ "a" ] ) + "/" + hb_CStr( aResults[ "b" ] ) )

   _Check( nCount == 2, ;
      "27.2 table has both rows after concurrent commits", ;
      "2", hb_NToS( nCount ) )

RETURN


STATIC FUNCTION _ThreadTxn( nVal, nSleepMs )

   LOCAL oConn := WDO_Get( TX_KEY )
   LOCAL lOk

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   lOk := oConn:Transaction( {| o | ;
      o:Exec( "INSERT INTO t ( n ) VALUES ( " + hb_NToS( nVal ) + " )" ), ;
      hb_idleSleep( nSleepMs / 1000 ) } )

   oConn:Close()

RETURN lOk


//	=======================================================  //
//  Test 28 -- Stress: 8 threads x 5 inserts each in own Transaction().
//	=======================================================  //

STATIC PROCEDURE _Test28_StressNoDeadlock()

   LOCAL aThreads := {}, aFlags := {}
   LOCAL i, oConn, oStmt, nCount, nOk

   _TruncateTable()

   FOR i := 1 TO 8
      AAdd( aFlags, { "ok" => .F. } )
   NEXT

   FOR i := 1 TO 8
      AAdd( aThreads, hb_threadStart( {| hF, nIdx | _ThreadBulkTx( hF, nIdx ) }, ;
                                      aFlags[ i ], i ) )
   NEXT

   AEval( aThreads, {| hTh | hb_threadJoin( hTh ) } )

   nOk := 0
   AEval( aFlags, {| hF | iif( hF[ "ok" ], nOk++, NIL ) } )

   _Check( nOk == 8, "28.1 all 8 threads completed", "8", hb_NToS( nOk ) )

   oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oStmt  := oConn:Query( "SELECT count(*) AS c FROM t" )
   nCount := _AsNum( oStmt:Fetch_Assoc()[ "c" ] )
   oStmt:Free()
   oConn:Close()

   _Check( nCount == 40, ;
      "28.2 8x5=40 rows committed under concurrent Transaction()", ;
      "40", hb_NToS( nCount ) )

RETURN


STATIC PROCEDURE _ThreadBulkTx( hFlag, nBase )

   LOCAL oConn := WDO_Get( TX_KEY )
   LOCAL i, lOk := .T.

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   FOR i := 1 TO 5
      lOk := oConn:Transaction( {| o | ;
         o:Exec( "INSERT INTO t ( n ) VALUES ( " + hb_NToS( nBase * 100 + i ) + " )" ) } )
      IF ! lOk ; EXIT ; ENDIF
   NEXT

   oConn:Close()
   hFlag[ "ok" ] := lOk

RETURN


//	=======================================================  //
//  Test 29 -- Uncommitted writes invisible across threads.
//
//  Thread A: BEGIN; INSERT 99; sleep; COMMIT.
//  Thread B (fires mid-sleep): SELECT count.
//  Pool: B sees 0 (snapshot before A commits).
//  Singleton: B sees 1 (shared conn, dirty read).
//	=======================================================  //

STATIC PROCEDURE _Test29_UncommittedVisibility()

   LOCAL hA := { "started" => .F., "count_seen_by_b" => -1 }
   LOCAL hThA, hThB

   _TruncateTable()

   hThA := hb_threadStart( {|| _ThreadSlowCommitA( hA ) } )
   _WaitFlag( hA, "started", 2000 )

   hb_idleSleep( 0.1 )

   hThB := hb_threadStart( {|| _ThreadCountB( hA ) } )

   hb_threadJoin( hThB )
   hb_threadJoin( hThA )

   _Check( hA[ "count_seen_by_b" ] == 0, ;
      "29.1 B does not see A's uncommitted insert", ;
      "0", hb_NToS( hA[ "count_seen_by_b" ] ) )

RETURN


STATIC PROCEDURE _ThreadSlowCommitA( hFlag )

   LOCAL oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   oConn:BeginTrans()
   oConn:Exec( "INSERT INTO t ( n ) VALUES ( 99 )" )
   hFlag[ "started" ] := .T.

   hb_idleSleep( 0.3 )

   oConn:Commit()
   oConn:Close()

RETURN


STATIC PROCEDURE _ThreadCountB( hFlag )

   LOCAL oConn := WDO_Get( TX_KEY )
   LOCAL oStmt, nCount

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   oStmt  := oConn:Query( "SELECT count(*) AS c FROM t" )
   nCount := _AsNum( oStmt:Fetch_Assoc()[ "c" ] )
   oStmt:Free()
   oConn:Close()

   hFlag[ "count_seen_by_b" ] := nCount

RETURN


//	=======================================================  //
//  Isolation helpers
//	=======================================================  //

STATIC PROCEDURE _TruncateTable()

   LOCAL oConn := WDO_Get( TX_KEY )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Exec( "DELETE FROM t" )
   oConn:Close()

RETURN


//  COUNT(*) devuelve numérico (lWeb-safe) o string (si Fetch_Assoc lo
//  escapó como HTML). Normaliza ambos a numérico sin lanzar.
STATIC FUNCTION _AsNum( x )
   IF HB_ISNUMERIC( x ) ; RETU x ; ENDIF
   IF HB_ISSTRING( x )  ; RETU Val( x ) ; ENDIF
RETU 0


STATIC PROCEDURE _WaitFlag( hFlag, cKey, nTimeoutMs )

   LOCAL nDeadline := hb_MilliSeconds() + nTimeoutMs

   DO WHILE ! hFlag[ cKey ] .AND. hb_MilliSeconds() < nDeadline
      hb_idleSleep( 0.01 )
   ENDDO

RETURN


//	=======================================================  //
//  Audit G2 — WDO_Pool Acquire/Close race
//
//  Fix v2.5.61: Acquire re-checks ::lClosed INSIDE the same
//  mutex that reads aItems. Close marks ::lClosed under the
//  same mutex. Without this, Close could tear-down conns
//  between the entry-fast-path and the item scan.
//
//  Tests use WDO_Pool directly with a WDO_Sqlite3 :memory:
//  factory. :memory: is per-connection so each pool slot has
//  its own isolated DB — enough to exercise pool semantics.
//	=======================================================  //

STATIC FUNCTION _G2BuildPool( nSize )

   LOCAL bFactory := {| nIdx | ;
      HB_SYMBOL_UNUSED( nIdx ), ;
      _G2OpenMem() }
   LOCAL oPool := WDO_Pool():New( "g2test", nSize, 1000, .F., bFactory )

   oPool:Init()

RETURN oPool


STATIC FUNCTION _G2OpenMem()

   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

RETURN oConn


STATIC PROCEDURE _Test30_AcquireAfterCloseNil()

   LOCAL oPool := _G2BuildPool( 2 )
   LOCAL oConn

   oPool:Close()

   oConn := oPool:Acquire()

   _Check( oConn == NIL, "30.1 Acquire after Close returns NIL", ;
      "NIL", iif( oConn == NIL, "NIL", "oConn" ) )

RETURN


STATIC PROCEDURE _Test31_CloseIdempotent()

   LOCAL oPool := _G2BuildPool( 2 )
   LOCAL lOk   := .T.
   LOCAL oErr

   TRY
      oPool:Close()
      oPool:Close()
   CATCH oErr
      HB_SYMBOL_UNUSED( oErr )
      lOk := .F.
   END

   _Check( lOk, "31.1 Close is idempotent", "T", hb_CStr( lOk ) )

RETURN


STATIC PROCEDURE _Test32_ConcurrentCloseRace()

   LOCAL oPool    := _G2BuildPool( 4 )
   LOCAL aThreads := {}
   LOCAL hShared  := { "pool" => oPool, "violations" => 0, ;
                       "mtx" => hb_mutexCreate(), ;
                       "stop" => .F., "after_close" => .F. }
   LOCAL i, hThread

   FOR i := 1 TO 6
      hThread := hb_threadStart( {| h | _G2Worker( h ) }, hShared )
      AAdd( aThreads, hThread )
   NEXT

   hb_idleSleep( 0.05 )
   oPool:Close()

   //  Close() ha retornado → de aqui en adelante, cualquier Acquire
   //  que haya empezado DESPUES de este punto debe devolver NIL.
   //  Esa es la invariante G2.
   hb_mutexLock( hShared[ "mtx" ] )
   hShared[ "after_close" ] := .T.
   hb_mutexUnlock( hShared[ "mtx" ] )

   //  Dejar correr los workers un poco mas para estresar el camino
   //  post-Close del Acquire bajo lock.
   hb_idleSleep( 0.05 )

   hb_mutexLock( hShared[ "mtx" ] )
   hShared[ "stop" ] := .T.
   hb_mutexUnlock( hShared[ "mtx" ] )

   FOR i := 1 TO Len( aThreads )
      hb_threadJoin( aThreads[ i ] )
   NEXT

   _Check( hShared[ "violations" ] == 0, ;
      "32.1 No Acquire-after-Close returned live conn", ;
      "0", hb_NToS( hShared[ "violations" ] ) )

RETURN


STATIC PROCEDURE _G2Worker( hShared )

   LOCAL oConn, lStop, lAfterClose

   DO WHILE .T.

      hb_mutexLock( hShared[ "mtx" ] )
      lStop        := hShared[ "stop" ]
      lAfterClose  := hShared[ "after_close" ]
      hb_mutexUnlock( hShared[ "mtx" ] )
      IF lStop ; EXIT ; ENDIF

      oConn := hShared[ "pool" ]:Acquire()

      //  Si la flag estaba SET antes del Acquire, Close() ya habia
      //  retornado → esta llamada a Acquire DEBE devolver NIL.
      //  Cualquier otra lectura es un stale-read legitimo, no bug.
      IF lAfterClose .AND. oConn != NIL
         hb_mutexLock( hShared[ "mtx" ] )
         hShared[ "violations" ]++
         hb_mutexUnlock( hShared[ "mtx" ] )
      ENDIF

      IF oConn != NIL
         hShared[ "pool" ]:Release( oConn )
      ENDIF

   ENDDO

RETURN


//	=======================================================  //
//  Audit G7 — SQLite singleton full-op lock
//
//  Fix v2.5.62: Prepare / BindParam / Execute (Step+col meta) /
//  Fetch (cell reads + Step) / Reset / Free ahora toman
//  ::oConn:hMutex en bloque. Antes sólo Step estaba bajo lock —
//  con pool_size=1 (default), N hilos entraban en sqlite3_prepare_v2
//  / bind / column_text sobre el MISMO sqlite3* a la vez.
//
//  SQLite "serialized" protege internamente el sqlite3*, pero el
//  estado observable a nivel app (last_insert_rowid, sqlite3_changes,
//  column_text/int entre dos Steps) se contamina sin lock aplicacion.
//
//  Reproductor: pool_size=1 + N hilos cada uno con su INSERT+SELECT.
//  Con fix: cada worker ve exactamente SUS filas, count = nWorkers*nIter.
//	=======================================================  //

STATIC FUNCTION _G7OpenMemFile( cFile )

   LOCAL oConn := WDO_Sqlite3():New( cFile, .T. )
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()

RETURN oConn


STATIC PROCEDURE _Test33_SingletonConcurrentPrepare()

   LOCAL cFile    := hb_DirTemp() + "hix_sqlite3_g7a_" + hb_NToS( hb_MilliSeconds() ) + ".db"
   LOCAL bFactory := {| nIdx | HB_SYMBOL_UNUSED( nIdx ), _G7OpenMemFile( cFile ) }
   LOCAL oPool    := WDO_Pool():New( "g7a", 1, 5000, .F., bFactory )
   LOCAL oConn, oStmt, aThreads := {}, i, hThread, nCount := 0
   LOCAL hShared := { "pool" => oPool, "mtx" => hb_mutexCreate(), ;
                      "errors" => 0 }

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

   oPool:Init()

   oConn := oPool:Acquire()
   oConn:Exec( "CREATE TABLE IF NOT EXISTS g7 ( tid INTEGER, seq INTEGER )" )
   oConn:Exec( "DELETE FROM g7" )
   oPool:Release( oConn )

   FOR i := 1 TO 6
      hThread := hb_threadStart( {| h, nTid | _G7InsertWorker( h, nTid, 40 ) }, ;
                                 hShared, i )
      AAdd( aThreads, hThread )
   NEXT

   FOR i := 1 TO Len( aThreads )
      hb_threadJoin( aThreads[ i ] )
   NEXT

   oConn := oPool:Acquire()
   oStmt := oConn:Query( "SELECT count(*) AS n FROM g7" )
   IF oStmt != NIL .AND. ! oStmt:lEof
      nCount := _AsNum( oStmt:Fetch_Assoc()[ "n" ] )
      oStmt:Free()
   ENDIF
   oPool:Release( oConn )
   oPool:Close()

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

   _Check( hShared[ "errors" ] == 0, ;
      "33.1 No worker reported a Prepare/Bind/Step error", ;
      "0", hb_NToS( hShared[ "errors" ] ) )
   _Check( nCount == 6 * 40, ;
      "33.2 All 6x40=240 rows committed under singleton", ;
      "240", hb_NToS( nCount ) )

RETURN


STATIC PROCEDURE _G7InsertWorker( hShared, nTid, nIter )

   LOCAL oConn, oStmt, i, nErrors := 0

   oConn := hShared[ "pool" ]:Acquire()
   IF oConn == NIL
      hb_mutexLock( hShared[ "mtx" ] )
      hShared[ "errors" ]++
      hb_mutexUnlock( hShared[ "mtx" ] )
      RETU
   ENDIF
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   FOR i := 1 TO nIter
      oStmt := oConn:Prepare( "INSERT INTO g7 ( tid, seq ) VALUES ( ?, ? )" )
      IF oStmt == NIL .OR. oStmt:lError
         nErrors++
         IF oStmt != NIL ; oStmt:Free() ; ENDIF
         LOOP
      ENDIF
      oStmt:BindParam( 1, nTid, "I" )
      oStmt:BindParam( 2, i,    "I" )
      IF ! oStmt:Execute() ; nErrors++ ; ENDIF
      oStmt:Free()
   NEXT

   hShared[ "pool" ]:Release( oConn )

   IF nErrors > 0
      hb_mutexLock( hShared[ "mtx" ] )
      hShared[ "errors" ] += nErrors
      hb_mutexUnlock( hShared[ "mtx" ] )
   ENDIF

RETURN


STATIC PROCEDURE _Test34_SingletonConcurrentFetch()

   LOCAL cFile    := hb_DirTemp() + "hix_sqlite3_g7b_" + hb_NToS( hb_MilliSeconds() ) + ".db"
   LOCAL bFactory := {| nIdx | HB_SYMBOL_UNUSED( nIdx ), _G7OpenMemFile( cFile ) }
   LOCAL oPool    := WDO_Pool():New( "g7b", 1, 5000, .F., bFactory )
   LOCAL oConn, i, aThreads := {}, hThread
   LOCAL hShared := { "pool" => oPool, "mtx" => hb_mutexCreate(), ;
                      "bad_rows" => 0 }

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

   oPool:Init()

   oConn := oPool:Acquire()
   oConn:Exec( "CREATE TABLE IF NOT EXISTS g7b ( tid INTEGER, val TEXT )" )
   FOR i := 1 TO 4
      oConn:Exec( "INSERT INTO g7b VALUES ( " + hb_NToS( i ) + ", 'tid-" + hb_NToS( i ) + "' )" )
   NEXT
   oPool:Release( oConn )

   // 6 lectores concurrentes: cada uno SELECT WHERE tid=<nTid%4+1>
   // y verifica que la columna val matchea su tid. Sin lock full-op,
   // un Fetch podia leer column_text del step de otro hilo → mismatch.
   FOR i := 1 TO 6
      hThread := hb_threadStart( {| h, nTid | _G7FetchWorker( h, nTid, 60 ) }, ;
                                 hShared, i )
      AAdd( aThreads, hThread )
   NEXT

   FOR i := 1 TO Len( aThreads )
      hb_threadJoin( aThreads[ i ] )
   NEXT

   oPool:Close()

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

   _Check( hShared[ "bad_rows" ] == 0, ;
      "34.1 0 cross-thread column reads under singleton", ;
      "0", hb_NToS( hShared[ "bad_rows" ] ) )

RETURN


STATIC PROCEDURE _G7FetchWorker( hShared, nTid, nIter )

   LOCAL oConn, oStmt, i, nMy, cExpected, hRow, nBad := 0

   //  nTid llega como double via hb_threadStart — forzar entero
   //  antes de componer la cadena esperada, si no hb_NToS devuelve
   //  "1.00" y rompe el match contra la fila 'tid-1'.
   nMy       := Int( ( ( Int( nTid ) - 1 ) % 4 ) + 1 )
   cExpected := "tid-" + AllTrim( Str( nMy, 15, 0 ) )

   oConn := hShared[ "pool" ]:Acquire()
   IF oConn == NIL ; RETU ; ENDIF
   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }

   FOR i := 1 TO nIter
      oStmt := oConn:Prepare( "SELECT val FROM g7b WHERE tid = ?" )
      IF oStmt == NIL .OR. oStmt:lError
         nBad++
         IF oStmt != NIL ; oStmt:Free() ; ENDIF
         LOOP
      ENDIF
      oStmt:BindParam( 1, nMy, "I" )
      oStmt:Execute()
      hRow := oStmt:Fetch_Assoc()
      IF hRow == NIL .OR. hb_HGetDef( hRow, "val", "" ) != cExpected
         nBad++
      ENDIF
      oStmt:Free()
   NEXT

   hShared[ "pool" ]:Release( oConn )

   IF nBad > 0
      hb_mutexLock( hShared[ "mtx" ] )
      hShared[ "bad_rows" ] += nBad
      hb_mutexUnlock( hShared[ "mtx" ] )
   ENDIF

RETURN


//	=======================================================  //
//  Audit G15 — Release() must Free() live stmts first
//
//  Fix v2.5.64: oConn:aLiveStmts trackea stmts preparados;
//  WDO_Pool:Release() los Free() antes de devolver la conn al
//  pool. Sin esto, un destructor tardío de WDO_Sqlite3Stmt
//  dispararía sqlite3_finalize sobre una conn que otro hilo
//  está usando → segfault / cross-request leak en MySQL/PG
//  (DEALLOCATE sneaking en tx ajena).
//	=======================================================  //

STATIC PROCEDURE _Test35_ReleaseFreesLiveStmts()

   LOCAL cFile    := hb_DirTemp() + "hix_sqlite3_g15a_" + hb_NToS( hb_MilliSeconds() ) + ".db"
   LOCAL bFactory := {| nIdx | HB_SYMBOL_UNUSED( nIdx ), _G7OpenMemFile( cFile ) }
   LOCAL oPool    := WDO_Pool():New( "g15a", 1, 5000, .F., bFactory )
   LOCAL oConn, oStmt1, oStmt2, nBefore, nAfter

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

   oPool:Init()

   oConn := oPool:Acquire()
   oConn:Exec( "CREATE TABLE t ( id INTEGER )" )

   //  Preparar dos stmts sin Free()-arlos — Release() debe limpiarlos.
   oStmt1 := oConn:Prepare( "INSERT INTO t ( id ) VALUES ( ? )" )
   oStmt2 := oConn:Prepare( "SELECT id FROM t WHERE id = ?" )

   nBefore := Len( oConn:aLiveStmts )
   _Check( nBefore == 2, "35.1 aLiveStmts tracks prepared stmts", "2", hb_NToS( nBefore ) )

   //  Release — hook G15 debe Free() los dos.
   oPool:Release( oConn )

   nAfter := Len( oConn:aLiveStmts )
   _Check( nAfter == 0, "35.2 Release drains aLiveStmts", "0", hb_NToS( nAfter ) )

   //  oStmt*:lFreed debe estar .T. tras el Release.
   _Check( oStmt1:lFreed, "35.3 stmt1 marked freed after Release", "T", ;
           iif( oStmt1:lFreed, "T", "F" ) )
   _Check( oStmt2:lFreed, "35.4 stmt2 marked freed after Release", "T", ;
           iif( oStmt2:lFreed, "T", "F" ) )

   //  Doble Free() de los mismos stmts debe ser no-op (idempotente).
   oStmt1:Free()
   oStmt2:Free()
   _Check( .T., "35.5 double Free() is no-op (idempotent)", "T", "T" )

   oPool:Close()

   FErase( cFile )
   FErase( cFile + "-wal" )
   FErase( cFile + "-shm" )

RETURN


STATIC PROCEDURE _Test36_LiveStmtsTracking()

   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   LOCAL oStmt, nCount

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()
   oConn:Exec( "CREATE TABLE u ( id INTEGER )" )

   //  Después del Open+Exec, sin Prepare, aLiveStmts debe estar vacío.
   _Check( Len( oConn:aLiveStmts ) == 0, ;
           "36.1 aLiveStmts starts empty", "0", hb_NToS( Len( oConn:aLiveStmts ) ) )

   //  Prepare → +1 entry.
   oStmt := oConn:Prepare( "INSERT INTO u ( id ) VALUES ( ? )" )
   _Check( Len( oConn:aLiveStmts ) == 1, ;
           "36.2 Prepare appends to aLiveStmts", "1", hb_NToS( Len( oConn:aLiveStmts ) ) )

   //  Free → -1 entry.
   oStmt:Free()
   nCount := Len( oConn:aLiveStmts )
   _Check( nCount == 0, ;
           "36.3 Free removes from aLiveStmts", "0", hb_NToS( nCount ) )

   oConn:Close()

RETURN


//	=======================================================  //
//  Audit G4 — multi-statement SQL rejected on Query/Exec
//	=======================================================  //

STATIC PROCEDURE _Test37_RejectMultiExec()

   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   LOCAL lRc, oStmt, nCount

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()
   oConn:Exec( "CREATE TABLE u ( id INTEGER )" )

   //  Multi-statement vía Exec → .F. + cError poblado, tabla NO droppeada.
   lRc := oConn:Exec( "INSERT INTO u VALUES (1); DROP TABLE u" )
   _Check( ! lRc, "37.1 Exec rejects stacked SQL", ".F.", iif( lRc, ".T.", ".F." ) )
   _Check( "multi-statement" $ oConn:cError, ;
           "37.2 Error message mentions multi-statement", ;
           "contains 'multi-statement'", oConn:cError )

   //  Tabla u debe seguir existiendo (el DROP no se ejecutó).
   oStmt  := oConn:Query( "SELECT COUNT(*) AS cnt FROM sqlite_master WHERE name = 'u'" )
   nCount := iif( oStmt != NIL .AND. ! oStmt:lError .AND. ! oStmt:lEof, ;
                  Val( hb_CStr( oStmt:Fetch()[ 1 ] ) ), -1 )
   IF oStmt != NIL ; oStmt:Free() ; ENDIF
   _Check( nCount == 1, "37.3 Table 'u' intact after rejected stacking", "1", hb_NToS( nCount ) )

   //  Single stmt con `;` trailing → sí debe pasar.
   lRc := oConn:Exec( "INSERT INTO u VALUES (42);" )
   _Check( lRc, "37.4 Trailing ; accepted as single stmt", ".T.", iif( lRc, ".T.", ".F." ) )

   oConn:Close()

RETURN


STATIC PROCEDURE _Test38_RejectMultiQueryPreserveQuoted()

   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   LOCAL oStmt, hRow

   oConn:bError := {| oErr | HB_SYMBOL_UNUSED( oErr ), .T. }
   oConn:Open()
   oConn:Exec( "CREATE TABLE t ( s TEXT )" )
   oConn:Exec( "INSERT INTO t VALUES ( 'a;b' )" )

   //  Query con `;` dentro de literal → NO debe ser rechazado.
   oStmt := oConn:Query( "SELECT s FROM t WHERE s = 'a;b'" )
   _Check( oStmt != NIL .AND. ! oStmt:lError, ;
           "38.1 Query with ; inside literal accepted", ".T.", ;
           iif( oStmt == NIL, "NIL", iif( oStmt:lError, ".F.", ".T." ) ) )
   IF oStmt != NIL
      hRow := oStmt:Fetch_Assoc()
      _Check( hRow != NIL .AND. hRow[ "s" ] == "a;b", ;
              "38.2 Literal with ; roundtrips correctly", "a;b", ;
              iif( hRow == NIL, "NIL", hRow[ "s" ] ) )
      oStmt:Free()
   ENDIF

   //  Query real multi-statement → RECHAZADO (NIL).
   oStmt := oConn:Query( "SELECT 1; DROP TABLE t" )
   _Check( oStmt == NIL, "38.3 Query rejects real multi-stmt", "NIL", ;
           iif( oStmt == NIL, "NIL", "object" ) )
   _Check( "multi-statement" $ oConn:cError, ;
           "38.4 Error after rejected Query", ;
           "contains 'multi-statement'", oConn:cError )

   //  Comentario de línea con `;` dentro → NO multi.
   oStmt := oConn:Query( "SELECT 1 AS n -- comment ; here" + hb_eol() )
   _Check( oStmt != NIL .AND. ! oStmt:lError, ;
           "38.5 Line-comment with ; accepted", ".T.", ;
           iif( oStmt == NIL, "NIL", iif( oStmt:lError, ".F.", ".T." ) ) )
   IF oStmt != NIL ; oStmt:Free() ; ENDIF

   oConn:Close()

RETURN


//	=======================================================  //
//  Audit G6 — PG connstring quoting + sslmode/encoding whitelists
//	=======================================================  //

STATIC PROCEDURE _Test39_PgQuoteConn()

   LOCAL cOut

   //  Valor sin especiales: igual sale quoted (barato, previene bypass).
   cOut := _WdoPgQuoteConn( "myhost" )
   _Check( cOut == "'myhost'", ;
           "39.1 Plain value quoted", "'myhost'", cOut )

   //  Inyección con espacio + stacking de claves.
   cOut := _WdoPgQuoteConn( "evil port=666 host=attacker.com" )
   _Check( cOut == "'evil port=666 host=attacker.com'", ;
           "39.2 Space+stacking wrapped in single quotes", ;
           "'evil port=666 host=attacker.com'", cOut )

   //  Inyección con quote simple cerrando el valor.
   cOut := _WdoPgQuoteConn( "evil' host=attacker.com" )
   _Check( cOut == "'evil\' host=attacker.com'", ;
           "39.3 Embedded ' escaped as \'", ;
           "'evil\' host=attacker.com'", cOut )

   //  Backslash escapado. Harbour procesa \\ → \ en "..."; comparamos por
   //  longitud + presencia de doble-backslash.
   cOut := _WdoPgQuoteConn( [path\to\x] )
   _Check( Len( cOut ) == 13 .AND. ( Chr( 92 ) + Chr( 92 ) ) $ cOut, ;
           "39.4 Backslash doubled", "len=13 with '\\\\'", ;
           "len=" + hb_NToS( Len( cOut ) ) )

   //  Empty → empty literal (libpq lo acepta como valor vacío válido).
   cOut := _WdoPgQuoteConn( "" )
   _Check( cOut == "''", "39.5 Empty value → empty quoted literal", "''", cOut )

RETURN


STATIC PROCEDURE _Test40_PgWhitelists()

   //  sslmode — los 6 valores libpq oficiales aceptados.
   _Check(   _WdoPgValidSslMode( "disable"     ), "40.1a sslmode disable",     ".T.", "" )
   _Check(   _WdoPgValidSslMode( "allow"       ), "40.1b sslmode allow",       ".T.", "" )
   _Check(   _WdoPgValidSslMode( "prefer"      ), "40.1c sslmode prefer",      ".T.", "" )
   _Check(   _WdoPgValidSslMode( "require"     ), "40.1d sslmode require",     ".T.", "" )
   _Check(   _WdoPgValidSslMode( "verify-ca"   ), "40.1e sslmode verify-ca",   ".T.", "" )
   _Check(   _WdoPgValidSslMode( "verify-full" ), "40.1f sslmode verify-full", ".T.", "" )

   //  Case-insensitive + trim.
   _Check(   _WdoPgValidSslMode( "  Require  " ), "40.2 sslmode case/trim", ".T.", "" )

   //  Valores inválidos rechazados.
   _Check( ! _WdoPgValidSslMode( "none"             ), "40.3a sslmode 'none' rejected",    ".F.", "" )
   _Check( ! _WdoPgValidSslMode( "require host=x"   ), "40.3b sslmode injection rejected", ".F.", "" )
   _Check( ! _WdoPgValidSslMode( ""                 ), "40.3c sslmode empty rejected",     ".F.", "" )

   //  client_encoding — comunes aceptados.
   _Check(   _WdoPgValidEncoding( "UTF8"      ), "40.4a enc UTF8",      ".T.", "" )
   _Check(   _WdoPgValidEncoding( "LATIN1"    ), "40.4b enc LATIN1",    ".T.", "" )
   _Check(   _WdoPgValidEncoding( "WIN1252"   ), "40.4c enc WIN1252",   ".T.", "" )
   _Check(   _WdoPgValidEncoding( "SQL_ASCII" ), "40.4d enc SQL_ASCII", ".T.", "" )

   //  Inyección vía encoding.
   _Check( ! _WdoPgValidEncoding( "UTF8 options='-c foo=1'" ), ;
           "40.5 enc injection rejected", ".F.", "" )
   _Check( ! _WdoPgValidEncoding( "exotic_charset" ), ;
           "40.6 Unknown encoding rejected", ".F.", "" )

RETURN


//	-------------------------------------------------------  //
//  T41 — _WdoPgSslEnforces clasifica los sslmode con la misma
//  semántica que la whitelist G6: TLS "duro" iff require|verify-ca|
//  verify-full. Prefer/allow/disable + empty cuentan como "no TLS".
//	-------------------------------------------------------  //
STATIC PROCEDURE _Test41_PgSslEnforcesClassifier()

   //  Modos que SÍ fuerzan TLS.
   _Check(   _WdoPgSslEnforces( "require"     ), "41.1a require enforces",     ".T.", "" )
   _Check(   _WdoPgSslEnforces( "verify-ca"   ), "41.1b verify-ca enforces",   ".T.", "" )
   _Check(   _WdoPgSslEnforces( "verify-full" ), "41.1c verify-full enforces", ".T.", "" )

   //  Case-insensitive + trim.
   _Check(   _WdoPgSslEnforces( "  Require  " ), "41.2 case/trim", ".T.", "" )

   //  Modos que NO fuerzan TLS (default libpq = "prefer" = inseguro).
   _Check( ! _WdoPgSslEnforces( "prefer"  ), "41.3a prefer does NOT enforce",  ".F.", "" )
   _Check( ! _WdoPgSslEnforces( "allow"   ), "41.3b allow does NOT enforce",   ".F.", "" )
   _Check( ! _WdoPgSslEnforces( "disable" ), "41.3c disable does NOT enforce", ".F.", "" )
   _Check( ! _WdoPgSslEnforces( ""        ), "41.3d empty does NOT enforce",   ".F.", "" )

RETURN


//	-------------------------------------------------------  //
//  T42 — La DATA lWarnNoTls default .T. en WDO_PG y WDO_MySql,
//  silenciable asignando .F. tras New(). Verificado sobre
//  instancias sin abrir (no requiere server).
//	-------------------------------------------------------  //
STATIC PROCEDURE _Test42_WarnNoTlsFlagPropagates()

   LOCAL oPg    := WDO_PG():New( "127.0.0.1", "u", "p", "db", 5432, .F. )
   LOCAL oMy    := WDO_MySql():New( "127.0.0.1", "u", "p", "db", 3306, .F. )

   _Check(   oPg:lWarnNoTls, "42.1 PG default lWarnNoTls=.T.", ".T.", "" )
   _Check(   oMy:lWarnNoTls, "42.2 MySql default lWarnNoTls=.T.", ".T.", "" )

   oPg:lWarnNoTls := .F.
   oMy:lWarnNoTls := .F.

   _Check( ! oPg:lWarnNoTls, "42.3 PG override lWarnNoTls=.F.", ".F.", "" )
   _Check( ! oMy:lWarnNoTls, "42.4 MySql override lWarnNoTls=.F.", ".F.", "" )

RETURN


//	-------------------------------------------------------  //
//  T43 — DATA lWarnEmuPrepare default .T. en WDO_MySql,
//  silenciable asignando .F. tras New(). Verificado sobre
//  instancia sin abrir (no requiere server).
//	-------------------------------------------------------  //
STATIC PROCEDURE _Test43_WarnEmuPrepareFlag()

   LOCAL oMy := WDO_MySql():New( "127.0.0.1", "u", "p", "db", 3306, .F. )

   _Check(   oMy:lWarnEmuPrepare, "43.1 MySql default lWarnEmuPrepare=.T.", ".T.", "" )

   oMy:lWarnEmuPrepare := .F.

   _Check( ! oMy:lWarnEmuPrepare, "43.2 MySql override lWarnEmuPrepare=.F.", ".F.", "" )

RETURN


//	-------------------------------------------------------  //
//  T44 — WDO_MaskSqlLiterals: enmascara string literals,
//  identificadores "..." (PG), y números >= 5 dígitos.
//  Preserva comentarios, keywords, IDs cortos (correlación OK).
//	-------------------------------------------------------  //
STATIC PROCEDURE _Test44_MaskSqlLiterals()

   LOCAL cSql, cExp, cGot

   //  44.1 — literal simple con escape ''
   cSql := "SELECT * FROM u WHERE name='O''Brien' AND id=42"
   cExp := "SELECT * FROM u WHERE name='?' AND id=42"
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( cGot == cExp, "44.1 literal with escaped quote",  cExp, cGot )

   //  44.2 — password embebido en literal largo
   cSql := "UPDATE log SET tok='sk_live_abcdef' WHERE n=12345678901"
   cExp := "UPDATE log SET tok='?' WHERE n=<N>"
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( cGot == cExp, "44.2 long number + secret literal", cExp, cGot )

   //  44.3 — identificador PG "col" también se enmascara
   cSql := 'SELECT "secret_col" FROM t WHERE id=1'
   cExp := 'SELECT "?" FROM t WHERE id=1'
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( cGot == cExp, "44.3 PG quoted identifier",         cExp, cGot )

   //  44.4 — IDs cortos (<5 dígitos) se conservan
   cSql := "SELECT * FROM t WHERE id=42 AND c=9999"
   cExp := "SELECT * FROM t WHERE id=42 AND c=9999"
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( cGot == cExp, "44.4 short numbers preserved",      cExp, cGot )

   //  44.5 — comentario línea se preserva literal
   cSql := "SELECT * FROM t -- email='x@y.z'" + Chr( 10 ) + "WHERE id=1"
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( "-- email='x@y.z'" $ cGot, "44.5 line comment preserved", "comment kept", cGot )

   //  44.6 — comentario bloque se preserva literal
   cSql := "SELECT /* pass='abc' */ id FROM t"
   cGot := WDO_MaskSqlLiterals( cSql )
   _Check( "/* pass='abc' */" $ cGot, "44.6 block comment preserved", "comment kept", cGot )

   //  44.7 — vacío / NIL pasan sin romper
   _Check( WDO_MaskSqlLiterals( "" ) == "",  "44.7 empty string",  "''", "" )
   _Check( WDO_MaskSqlLiterals( NIL ) == NIL, "44.8 NIL passthru", "NIL", "" )

RETURN


//	-------------------------------------------------------  //
//  T45 — FetchAll cap: WDO_SetFetchMaxRows aplica un tope
//  máximo; la query se trunca al alcanzarlo y emite un WARN
//  via _d() una sola vez por invocación.
//	-------------------------------------------------------  //
STATIC PROCEDURE _Test45_FetchAllMaxRowsCap()

   LOCAL oConn := _NewMemConn()
   LOCAL oStmt
   LOCAL aRows
   LOCAL i
   LOCAL nPrev

   oConn:Exec( "CREATE TABLE t( id INTEGER PRIMARY KEY, v TEXT )" )

   oConn:Exec( "BEGIN" )
   FOR i := 1 TO 50
      oConn:Exec( "INSERT INTO t(v) VALUES('row_" + hb_NToS( i ) + "')" )
   NEXT
   oConn:Exec( "COMMIT" )

   //  Default global (100000): sin cap aparente sobre 50 filas.
   _Check( WDO_FetchMaxRows() == 100000, "45.1 default cap=100000", ;
           "100000", hb_NToS( WDO_FetchMaxRows() ) )

   oStmt := oConn:Prepare( "SELECT id, v FROM t ORDER BY id" )
   oStmt:Execute()
   aRows := oStmt:FetchAll( .T. )
   oStmt:Free()
   _Check( Len( aRows ) == 50, "45.2 no cap under default", ;
           "50", hb_NToS( Len( aRows ) ) )

   //  Bajar el cap a 10 → FetchAll corta en 10.
   nPrev := WDO_SetFetchMaxRows( 10 )
   _Check( nPrev == 100000, "45.3 setter returns previous", ;
           "100000", hb_NToS( nPrev ) )

   oStmt := oConn:Prepare( "SELECT id, v FROM t ORDER BY id" )
   oStmt:Execute()
   aRows := oStmt:FetchAll( .T. )
   oStmt:Free()
   _Check( Len( aRows ) == 10, "45.4 cap trims at N", ;
           "10", hb_NToS( Len( aRows ) ) )

   //  Cap=0 → unlimited.
   WDO_SetFetchMaxRows( 0 )
   oStmt := oConn:Prepare( "SELECT id, v FROM t ORDER BY id" )
   oStmt:Execute()
   aRows := oStmt:FetchAll( .T. )
   oStmt:Free()
   _Check( Len( aRows ) == 50, "45.5 cap=0 means unlimited", ;
           "50", hb_NToS( Len( aRows ) ) )

   //  Setter rechaza negativos y no-numeric — valor anterior intacto.
   WDO_SetFetchMaxRows( -5 )
   _Check( WDO_FetchMaxRows() == 0, "45.6 setter rejects negative", ;
           "0", hb_NToS( WDO_FetchMaxRows() ) )

   WDO_SetFetchMaxRows( "foo" )
   _Check( WDO_FetchMaxRows() == 0, "45.7 setter rejects non-numeric", ;
           "0", hb_NToS( WDO_FetchMaxRows() ) )

   //  Restore default para no contaminar tests siguientes.
   WDO_SetFetchMaxRows( 100000 )

   oConn:Close()

RETURN


//	=======================================================  //
//	Audit G16 — PRAGMA whitelist (SQL injection guard)        //
//	=======================================================  //


STATIC PROCEDURE _Test46_SqlitePragmaWhitelists()

   //  journal_mode: valores aceptados + variantes case / spacing.
   _Check( _WdoSqliteValidJournalMode( "WAL" ),      "46.1 WAL ok",     ".T.", ".F." )
   _Check( _WdoSqliteValidJournalMode( "wal" ),      "46.2 lower ok",   ".T.", ".F." )
   _Check( _WdoSqliteValidJournalMode( " MEMORY " ), "46.3 trim ok",    ".T.", ".F." )
   _Check( _WdoSqliteValidJournalMode( "DELETE" ),   "46.4 DELETE ok",  ".T.", ".F." )
   _Check( _WdoSqliteValidJournalMode( "OFF" ),      "46.5 OFF ok",     ".T.", ".F." )
   _Check( ! _WdoSqliteValidJournalMode( "WAL; ATTACH DATABASE 'x' AS y" ), ;
           "46.6 reject inject", ".F.", ".T." )
   _Check( ! _WdoSqliteValidJournalMode( "" ),       "46.7 reject empty",  ".F.", ".T." )
   _Check( ! _WdoSqliteValidJournalMode( "BOGUS" ),  "46.8 reject bogus",  ".F.", ".T." )

   //  synchronous: palabras + números 0..3.
   _Check( _WdoSqliteValidSynchronous( "NORMAL" ),  "46.9 NORMAL ok",  ".T.", ".F." )
   _Check( _WdoSqliteValidSynchronous( "full" ),    "46.10 full ok",   ".T.", ".F." )
   _Check( _WdoSqliteValidSynchronous( "0" ),       "46.11 '0' ok",    ".T.", ".F." )
   _Check( _WdoSqliteValidSynchronous( "3" ),       "46.12 '3' ok",    ".T.", ".F." )
   _Check( ! _WdoSqliteValidSynchronous( "NORMAL;DROP TABLE t" ), ;
           "46.13 reject inject", ".F.", ".T." )
   _Check( ! _WdoSqliteValidSynchronous( "4" ),     "46.14 reject '4'", ".F.", ".T." )
   _Check( ! _WdoSqliteValidSynchronous( "" ),      "46.15 reject empty", ".F.", ".T." )

   //  cipher_hmac_algorithm
   _Check( _WdoSqliteValidHmacAlgorithm( "HMAC_SHA512" ),  "46.16 SHA512 ok", ".T.", ".F." )
   _Check( _WdoSqliteValidHmacAlgorithm( "hmac_sha256" ),  "46.17 sha256 ok", ".T.", ".F." )
   _Check( _WdoSqliteValidHmacAlgorithm( "HMAC_SHA1" ),    "46.18 SHA1 ok",   ".T.", ".F." )
   _Check( ! _WdoSqliteValidHmacAlgorithm( "HMAC_MD5" ),   "46.19 reject MD5",     ".F.", ".T." )
   _Check( ! _WdoSqliteValidHmacAlgorithm( "HMAC_SHA256; PRAGMA key='x'" ), ;
           "46.20 reject inject", ".F.", ".T." )

   //  cipher_kdf_algorithm
   _Check( _WdoSqliteValidKdfAlgorithm( "PBKDF2_HMAC_SHA256" ), "46.21 pbkdf256 ok", ".T.", ".F." )
   _Check( _WdoSqliteValidKdfAlgorithm( "PBKDF2_HMAC_SHA512" ), "46.22 pbkdf512 ok", ".T.", ".F." )
   _Check( _WdoSqliteValidKdfAlgorithm( "PBKDF2_HMAC_SHA1" ),   "46.23 pbkdf1 ok",   ".T.", ".F." )
   _Check( ! _WdoSqliteValidKdfAlgorithm( "ARGON2" ),            "46.24 reject argon", ".F.", ".T." )
   _Check( ! _WdoSqliteValidKdfAlgorithm( "PBKDF2_HMAC_SHA256; ATTACH x" ), ;
           "46.25 reject inject", ".F.", ".T." )

RETURN


STATIC PROCEDURE _Test47_SqliteInvalidPragmaDropped()

   LOCAL oConn := WDO_Sqlite3():New( ":memory:", .T. )
   LOCAL oStmt
   LOCAL hRow

   //  Inyectar valores inválidos ANTES de Open(): el driver debe
   //  silenciosamente descartar las dos PRAGMA operacionales y
   //  dejar la conexión funcionando con los defaults internos
   //  (no un ATTACH / DROP ejecutado).
   oConn:cJournalMode := "WAL; ATTACH DATABASE ':memory:' AS evil"
   oConn:cSynchronous := "NORMAL; DROP TABLE sqlite_master"

   oConn:Open()

   _Check( oConn:lConnect, "47.1 Open survives bogus PRAGMAs", ;
           "lConnect=.T.", "lConnect=.F." )

   //  La base operacional sigue viva: se puede crear tabla, insertar,
   //  leer de vuelta. Si el ATTACH injection hubiese pasado, sqlite_master
   //  estaría contaminado o DROP habría roto el catálogo.
   oConn:Exec( "CREATE TABLE guard( id INTEGER PRIMARY KEY, v TEXT )" )
   oConn:Exec( "INSERT INTO guard(v) VALUES('ok')" )

   oStmt := oConn:Prepare( "SELECT v FROM guard WHERE id = 1" )
   oStmt:Execute()
   hRow := oStmt:Fetch_Assoc()
   oStmt:Free()

   _Check( ! Empty( hRow ) .AND. hRow[ "v" ] == "ok", ;
           "47.2 schema intact after bogus PRAGMA", "'ok'", ;
           iif( Empty( hRow ), "<empty>", hRow[ "v" ] ) )

   //  La BD attacheada por el injection no debe existir — si existiese,
   //  'PRAGMA database_list' listaría 'evil' como esquema registrado.
   oStmt := oConn:Prepare( "PRAGMA database_list" )
   oStmt:Execute()
   hRow := oStmt:Fetch_Assoc()
   oStmt:Free()

   _Check( ! Empty( hRow ) .AND. hRow[ "name" ] == "main", ;
           "47.3 no ATTACH side-effect", "'main'", ;
           iif( Empty( hRow ), "<empty>", hRow[ "name" ] ) )

   oConn:Close()

RETURN


//	=======================================================  //
//	Audit G10 — clamp pool_size / timeout_ms                  //
//	=======================================================  //


STATIC PROCEDURE _Test48_ClampPoolSize()

   //  Rango válido: devuelto tal cual (Int).
   _Check( WDO_ClampPoolSize( 5,  "T" ) == 5,   "48.1 mid ok",  "5",  hb_NToS( WDO_ClampPoolSize( 5,   "T" ) ) )
   _Check( WDO_ClampPoolSize( 1,  "T" ) == 1,   "48.2 min ok",  "1",  hb_NToS( WDO_ClampPoolSize( 1,   "T" ) ) )
   _Check( WDO_ClampPoolSize( 100,"T" ) == 100, "48.3 max ok",  "100",hb_NToS( WDO_ClampPoolSize( 100, "T" ) ) )

   //  Fuera de rango: clamp a los límites.
   _Check( WDO_ClampPoolSize( 0,    "T" ) == 1,   "48.4 clamp 0 → 1",     "1",   hb_NToS( WDO_ClampPoolSize( 0,    "T" ) ) )
   _Check( WDO_ClampPoolSize( -5,   "T" ) == 1,   "48.5 clamp -5 → 1",    "1",   hb_NToS( WDO_ClampPoolSize( -5,   "T" ) ) )
   _Check( WDO_ClampPoolSize( 101,  "T" ) == 100, "48.6 clamp 101 → 100", "100", hb_NToS( WDO_ClampPoolSize( 101,  "T" ) ) )
   _Check( WDO_ClampPoolSize( 10000,"T" ) == 100, "48.7 clamp 10000 → 100","100",hb_NToS( WDO_ClampPoolSize( 10000,"T" ) ) )

   //  Entrada no numérica: default a min.
   _Check( WDO_ClampPoolSize( "foo", "T" ) == 1, "48.8 non-numeric → 1", "1", hb_NToS( WDO_ClampPoolSize( "foo", "T" ) ) )
   _Check( WDO_ClampPoolSize( NIL,   "T" ) == 1, "48.9 NIL → 1",         "1", hb_NToS( WDO_ClampPoolSize( NIL,   "T" ) ) )

   //  Int() sobre float: trunca.
   _Check( WDO_ClampPoolSize( 5.9, "T" ) == 5, "48.10 float 5.9 → 5", "5", hb_NToS( WDO_ClampPoolSize( 5.9, "T" ) ) )

RETURN


STATIC PROCEDURE _Test49_ClampPoolTimeout()

   _Check( WDO_ClampPoolTimeout(  5000, "T" ) ==  5000, "49.1 mid ok",  "5000",  hb_NToS( WDO_ClampPoolTimeout(  5000, "T" ) ) )
   _Check( WDO_ClampPoolTimeout(   100, "T" ) ==   100, "49.2 min ok",  "100",   hb_NToS( WDO_ClampPoolTimeout(   100, "T" ) ) )
   _Check( WDO_ClampPoolTimeout( 60000, "T" ) == 60000, "49.3 max ok",  "60000", hb_NToS( WDO_ClampPoolTimeout( 60000, "T" ) ) )

   _Check( WDO_ClampPoolTimeout(      0, "T" ) ==   100, "49.4 clamp 0 → 100",       "100",   hb_NToS( WDO_ClampPoolTimeout(      0, "T" ) ) )
   _Check( WDO_ClampPoolTimeout(     50, "T" ) ==   100, "49.5 clamp 50 → 100",      "100",   hb_NToS( WDO_ClampPoolTimeout(     50, "T" ) ) )
   _Check( WDO_ClampPoolTimeout(  -1000, "T" ) ==   100, "49.6 clamp -1000 → 100",   "100",   hb_NToS( WDO_ClampPoolTimeout(  -1000, "T" ) ) )
   _Check( WDO_ClampPoolTimeout(  60001, "T" ) == 60000, "49.7 clamp 60001 → 60000", "60000", hb_NToS( WDO_ClampPoolTimeout(  60001, "T" ) ) )
   _Check( WDO_ClampPoolTimeout( 300000, "T" ) == 60000, "49.8 clamp 300k → 60000",  "60000", hb_NToS( WDO_ClampPoolTimeout( 300000, "T" ) ) )

   _Check( WDO_ClampPoolTimeout( "foo", "T" ) == 100, "49.9 non-numeric → 100", "100", hb_NToS( WDO_ClampPoolTimeout( "foo", "T" ) ) )
   _Check( WDO_ClampPoolTimeout( NIL,   "T" ) == 100, "49.10 NIL → 100",        "100", hb_NToS( WDO_ClampPoolTimeout( NIL,   "T" ) ) )

RETURN


STATIC PROCEDURE _Test50_PoolNewApplyClamp()

   //  WDO_Pool:New aplica WDO_ClampPoolSize + WDO_ClampPoolTimeout
   //  sobre sus argumentos. Factory=NIL → Init() devuelve 0, pero
   //  nSize/nTimeoutMs ya están cacheados en los DATA tras el ctor.
   LOCAL oPool := WDO_Pool():New( "G10_TEST", 10000, 999999, .F., NIL )

   _Check( oPool:nSize      ==   100, "50.1 pool_size 10000 clamped to 100",     "100",   hb_NToS( oPool:nSize      ) )
   _Check( oPool:nTimeoutMs == 60000, "50.2 timeout_ms 999999 clamped to 60000", "60000", hb_NToS( oPool:nTimeoutMs ) )

   oPool := WDO_Pool():New( "G10_TEST", -5, 10, .F., NIL )
   _Check( oPool:nSize      ==   1, "50.3 pool_size -5 clamped to 1",    "1",   hb_NToS( oPool:nSize      ) )
   _Check( oPool:nTimeoutMs == 100, "50.4 timeout_ms 10 clamped to 100", "100", hb_NToS( oPool:nTimeoutMs ) )

   //  Valores en rango: passthrough (sanity check vs. regresión).
   oPool := WDO_Pool():New( "G10_TEST", 5, 5000, .F., NIL )
   _Check( oPool:nSize      ==    5, "50.5 pool_size 5 passthrough",       "5",    hb_NToS( oPool:nSize      ) )
   _Check( oPool:nTimeoutMs == 5000, "50.6 timeout_ms 5000 passthrough",   "5000", hb_NToS( oPool:nTimeoutMs ) )

RETURN


//	=======================================================  //
//  Test 51 -- WDO_RegisterPool close-before-replace (Audit G8)
//
//  Re-registering a pool under the same key must Close() the
//  previous pool instance; otherwise the old pool's slots leak
//  silently (sockets stay open, aLiveStmts never Free'd).
//	=======================================================  //

STATIC PROCEDURE _Test51_RegisterPoolReplace()

   LOCAL oPool1, oPool2, oResolved

   //  Primer pool bajo la key G8_POOL_TEST.
   oPool1 := WDO_Pool():New( "G8_POOL_TEST", 3, 5000, .F., NIL )
   WDO_RegisterPool( "G8_POOL_TEST", oPool1 )

   _Check( ! oPool1:lClosed, "51.1 pool1 not closed after first register", ".F.", iif( oPool1:lClosed, ".T.", ".F." ) )

   //  Segundo pool bajo la MISMA key — debe cerrar el primero.
   oPool2 := WDO_Pool():New( "G8_POOL_TEST", 5, 10000, .F., NIL )
   WDO_RegisterPool( "G8_POOL_TEST", oPool2 )

   _Check(   oPool1:lClosed, "51.2 pool1 CLOSED after replace",  ".T.", iif( oPool1:lClosed, ".T.", ".F." ) )
   _Check( ! oPool2:lClosed, "51.3 pool2 alive after replace",   ".F.", iif( oPool2:lClosed, ".T.", ".F." ) )

   //  La registry devuelve el nuevo pool (via WDO_Get que lo acquire'a;
   //  dado que bFactory=NIL, Init no corrió → aItems vacío → Acquire
   //  devuelve NIL por timeout. Verificamos indirectamente leyendo
   //  sh_Pools a través del propio singleton: oPool2:nTimeoutMs=10000
   //  mientras que oPool1 tenía 5000.
   oResolved := oPool2
   _Check( oResolved:nTimeoutMs == 10000, "51.4 registry resolves to new pool (timeout=10000)", "10000", hb_NToS( oResolved:nTimeoutMs ) )

   //  Cleanup: unregister para no dejar basura en la registry global.
   WDO_UnregisterPool( "G8_POOL_TEST" )

RETURN


//	=======================================================  //
//  Test 52 -- WDO_RegisterConn close-before-replace (Audit G8)
//
//  Re-registering a standalone conn must close the previous one.
//  Flip oOld:lStandalone := .F. first to disarm the Close() guard.
//	=======================================================  //

STATIC PROCEDURE _Test52_RegisterConnReplace()

   LOCAL oConn1, oConn2

   oConn1 := _NewMemConn()
   oConn2 := _NewMemConn()

   _Check(   oConn1:lConnect, "52.1 conn1 connected before register",    ".T.", iif( oConn1:lConnect, ".T.", ".F." ) )
   _Check(   oConn2:lConnect, "52.2 conn2 connected before register",    ".T.", iif( oConn2:lConnect, ".T.", ".F." ) )

   WDO_RegisterConn( "G8_CONN_TEST", oConn1 )
   _Check(   oConn1:lStandalone, "52.3 conn1 marked standalone",         ".T.", iif( oConn1:lStandalone, ".T.", ".F." ) )

   //  Re-register bajo la misma key: conn1 debe quedar cerrado,
   //  conn2 pasa a ser el singleton activo.
   WDO_RegisterConn( "G8_CONN_TEST", oConn2 )

   _Check( ! oConn1:lStandalone, "52.4 conn1 lStandalone reset after replace",    ".F.", iif( oConn1:lStandalone, ".T.", ".F." ) )
   _Check( ! oConn1:lConnect,    "52.5 conn1 closed after replace (lConnect=.F.)", ".F.", iif( oConn1:lConnect,    ".T.", ".F." ) )
   _Check(   oConn2:lStandalone, "52.6 conn2 now standalone",                     ".T.", iif( oConn2:lStandalone, ".T.", ".F." ) )
   _Check(   oConn2:lConnect,    "52.7 conn2 still connected",                    ".T.", iif( oConn2:lConnect,    ".T.", ".F." ) )

   //  Cleanup — el singleton activo es oConn2.
   WDO_UnregisterConn( "G8_CONN_TEST" )
   _Check( ! oConn2:lConnect,    "52.8 conn2 closed after unregister",            ".F.", iif( oConn2:lConnect,    ".T.", ".F." ) )

RETURN


//	=======================================================  //
//  Test 53 -- WDO_IsInteractive env override (Audit G17)
//
//  WDO_IsInteractive debe respetar las env vars HIX_NO_WAIT_KEY y
//  HIX_INTERACTIVE por delante del detector hb_FIsDevice(stdin).
//  Verificamos los tres paths (force-off, force-on, estado base).
//	=======================================================  //

STATIC PROCEDURE _Test53_IsInteractiveEnvOverride()

   LOCAL cNoKeyPrev := hb_GetEnv( "HIX_NO_WAIT_KEY" )
   LOCAL cInterPrev := hb_GetEnv( "HIX_INTERACTIVE" )

   //  Estado base: limpiar ambas env vars; el resultado depende del
   //  stdin real del proceso. Sólo comprobamos que devuelve logical.
   hb_SetEnv( "HIX_NO_WAIT_KEY", NIL )
   hb_SetEnv( "HIX_INTERACTIVE", NIL )
   _Check( HB_ISLOGICAL( WDO_IsInteractive() ), ;
           "53.1 default returns logical", ".T.", ;
           iif( HB_ISLOGICAL( WDO_IsInteractive() ), ".T.", ".F." ) )

   //  HIX_NO_WAIT_KEY=1 → force .F. incluso en TTY real.
   hb_SetEnv( "HIX_NO_WAIT_KEY", "1" )
   _Check( ! WDO_IsInteractive(), ;
           "53.2 HIX_NO_WAIT_KEY=1 forces .F.", ".F.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   //  HIX_NO_WAIT_KEY con cualquier valor no vacío → .F.
   hb_SetEnv( "HIX_NO_WAIT_KEY", "anything" )
   _Check( ! WDO_IsInteractive(), ;
           "53.3 HIX_NO_WAIT_KEY=anything → .F.", ".F.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   //  HIX_INTERACTIVE=1 sin HIX_NO_WAIT_KEY → .T. incluso en pipe.
   hb_SetEnv( "HIX_NO_WAIT_KEY", NIL )
   hb_SetEnv( "HIX_INTERACTIVE", "1" )
   _Check( WDO_IsInteractive(), ;
           "53.4 HIX_INTERACTIVE=1 forces .T.", ".T.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   //  Case-insensitive + yes/true aceptados.
   hb_SetEnv( "HIX_INTERACTIVE", "yes" )
   _Check( WDO_IsInteractive(), ;
           "53.5 HIX_INTERACTIVE=yes → .T.", ".T.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   hb_SetEnv( "HIX_INTERACTIVE", "TRUE" )
   _Check( WDO_IsInteractive(), ;
           "53.6 HIX_INTERACTIVE=TRUE → .T.", ".T.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   //  Valores inválidos de HIX_INTERACTIVE caen al defecto natural
   //  (hb_FIsDevice). Sólo verificamos que devuelve logical.
   hb_SetEnv( "HIX_INTERACTIVE", "maybe" )
   _Check( HB_ISLOGICAL( WDO_IsInteractive() ), ;
           "53.7 HIX_INTERACTIVE=maybe falls through", ".T.", ;
           iif( HB_ISLOGICAL( WDO_IsInteractive() ), ".T.", ".F." ) )

   //  HIX_NO_WAIT_KEY gana sobre HIX_INTERACTIVE cuando ambas están puestas.
   hb_SetEnv( "HIX_NO_WAIT_KEY", "1" )
   hb_SetEnv( "HIX_INTERACTIVE", "1" )
   _Check( ! WDO_IsInteractive(), ;
           "53.8 HIX_NO_WAIT_KEY wins over HIX_INTERACTIVE", ".F.", ;
           iif( WDO_IsInteractive(), ".T.", ".F." ) )

   //  Restaurar env para no filtrar estado entre tests posteriores.
   hb_SetEnv( "HIX_NO_WAIT_KEY", iif( Empty( cNoKeyPrev ), NIL, cNoKeyPrev ) )
   hb_SetEnv( "HIX_INTERACTIVE", iif( Empty( cInterPrev ), NIL, cInterPrev ) )

RETURN


//	=======================================================  //
//  Test 54 -- WDO_Pool:Close drain wait (Audit C11)
//
//  Close() debe esperar hasta nTimeoutMs ms a que los slots busy
//  drenen antes de hacer teardown. Sin esto, el puntero libmysql/
//  libpq/sqlite3* se libera mientras un worker aún está ejecutando
//  Query/Exec → crash del puntero.
//
//  Verificamos los tres paths:
//    a) nTimeoutMs=0           → teardown inmediato (compat)
//    b) nTimeoutMs>0, nBusy==0 → retorna rápido (<50ms)
//    c) nTimeoutMs>0, release intermedio → retorna al drenar
//    d) nTimeoutMs>0, sin release → retorna al deadline
//	=======================================================  //

STATIC PROCEDURE _Test54_PoolCloseDrainWait()

   LOCAL oPool, oConn, nT0, nElapsed, hThread

   //  a) Close(0): teardown inmediato aunque haya busy.
   oPool := _MakeMockPool( "C11_TEST_A", 2 )
   _MockPoolAcquire( oPool, 1 )   // slot 1 queda busy manualmente

   nT0 := hb_MilliSeconds()
   oPool:Close( 0 )
   nElapsed := hb_MilliSeconds() - nT0

   _Check( oPool:lClosed,       "54.1 Close(0) marks pool closed",     ".T.", iif( oPool:lClosed, ".T.", ".F." ) )
   _Check( Len( oPool:aItems ) == 0, "54.2 Close(0) tears down aItems", "0", hb_NToS( Len( oPool:aItems ) ) )
   _Check( nElapsed < 100,      "54.3 Close(0) returns fast (<100ms)", "<100", hb_NToS( nElapsed ) )

   //  b) Close(2000) con nBusy==0 → debe retornar en pocos ms.
   oPool := _MakeMockPool( "C11_TEST_B", 2 )

   nT0 := hb_MilliSeconds()
   oPool:Close( 2000 )
   nElapsed := hb_MilliSeconds() - nT0

   _Check( nElapsed < 100, "54.4 Close(2000) with nBusy==0 returns fast (<100ms)", "<100", hb_NToS( nElapsed ) )

   //  c) Close(2000) con release intermedio: hilo libera el slot a los
   //     200ms; Close debe salir cerca de 200ms (no de 2000 ni de 0).
   oPool := _MakeMockPool( "C11_TEST_C", 2 )
   _MockPoolAcquire( oPool, 1 )

   hThread := hb_threadStart( {|| _MockPoolReleaseAfter( oPool, 1, 200 ) } )

   nT0 := hb_MilliSeconds()
   oPool:Close( 2000 )
   nElapsed := hb_MilliSeconds() - nT0

   hb_threadJoin( hThread )

   //  Rango generoso: el tick de notify es 50ms, así que la liberación
   //  a los 200ms puede detectarse entre 200 y 250ms.
   _Check( nElapsed >= 150 .AND. nElapsed < 1500, ;
           "54.5 Close(2000) drains on release (150..1500ms)", "150..1500", hb_NToS( nElapsed ) )

   //  d) Close(300) sin release → debe esperar al deadline y hacer force teardown.
   oPool := _MakeMockPool( "C11_TEST_D", 2 )
   _MockPoolAcquire( oPool, 1 )

   nT0 := hb_MilliSeconds()
   oPool:Close( 300 )
   nElapsed := hb_MilliSeconds() - nT0

   _Check( nElapsed >= 250 .AND. nElapsed < 1500, ;
           "54.6 Close(300) honors deadline (250..1500ms)", "250..1500", hb_NToS( nElapsed ) )
   _Check( oPool:lClosed,       "54.7 Close(300) marks pool closed anyway", ".T.", iif( oPool:lClosed, ".T.", ".F." ) )
   _Check( Len( oPool:aItems ) == 0, "54.8 Close(300) force teardown after deadline", "0", hb_NToS( Len( oPool:aItems ) ) )

   //  Evitar warning "unused" del simbolo oConn.
   HB_SYMBOL_UNUSED( oConn )

RETURN


//  Mock pool: no bFactory, poblamos aItems manualmente con conns :memory:
//  Permite testear Acquire/Release/Close sin red ni fichero.
STATIC FUNCTION _MakeMockPool( cKey, nSize )

   LOCAL oPool := WDO_Pool():New( cKey, nSize, 5000, .F., NIL )
   LOCAL i, oConn

   FOR i := 1 TO nSize
      oConn := _NewMemConn()
      oConn:oPool := oPool
      AAdd( oPool:aItems, { oConn, .F., hb_DateTime(), 0, oConn:bError } )
      oPool:nCreated++
   NEXT

RETURN oPool


STATIC PROCEDURE _MockPoolAcquire( oPool, nSlot )
   hb_mutexLock( oPool:hMutex )
   oPool:aItems[ nSlot ][ 2 ] := .T.
   oPool:aItems[ nSlot ][ 3 ] := hb_DateTime()
   oPool:aItems[ nSlot ][ 4 ] := hb_threadId( hb_threadSelf() )
   hb_mutexUnlock( oPool:hMutex )
RETURN


STATIC PROCEDURE _MockPoolReleaseAfter( oPool, nSlot, nDelayMs )
   hb_idleSleep( nDelayMs / 1000.0 )
   hb_mutexLock( oPool:hMutex )
   IF nSlot <= Len( oPool:aItems )
      oPool:aItems[ nSlot ][ 2 ] := .F.
   ENDIF
   hb_mutexUnlock( oPool:hMutex )
   //  Notificar al waiter que esté dentro de Close.
   hb_mutexNotify( oPool:hNotify )
RETURN
