/*	---------------------------------------------------------
	File.......: WDO.prg
	Description: Base WDO. Conexión a Bases de Datos. 
                Version for HIX
	Author.....: Carles Aubia Floresvi
	Date:......: 26/07/2019
	Updated:...: 25/09/2026
	--------------------------------------------------------- */
#include 'hix_const.ch'
#include 'hbclass.ch'
#include 'error.ch'

#define WDO_VERSION 		'2.0'

STATIC s_hWdoLoaded := {=>}
STATIC s_mtxWdoLoaded

//  Extended info registry — drivers register free-form key/value pairs
//  after a successful Open() (server version, client version, charset…).
//  Server banner iterates this hash in insertion order below "WDO Loaded".
STATIC s_hWdoInfo := {=>}
STATIC s_mtxWdoInfo

//  [G14] fetch_max_rows — safety cap global para FetchAll().
//  Default 100000. 0 = unlimited. Se puede cambiar en runtime vía
//  WDO_SetFetchMaxRows( N ). Protege contra FetchAll sobre tablas
//  grandes (OOM, worker bloqueado). Los drivers (MySQL/PG/SQLite3)
//  leen este cap en FetchAll y emiten UN único WARN por invocación
//  cuando se trunca — via WDO_FetchMaxRowsWarn( cDriver, cSqlHint ).
STATIC s_nFetchMaxRows := 100000

//	------------------------------------------------------- //

CLASS WDO

	DATA cError 								INIT ''
	
	CLASSDATA lShowError						INIT .t.
	CLASSDATA lLog								INIT .f.
	DATA bError
	
	METHOD New()		   
	METHOD Version()							INLINE WDO_VERSION
	METHOD VersionName()					INLINE 'WDO ' + WDO_VERSION
	
	METHOD SetError( cError )		
	METHOD GetError()						INLINE ::cError
   
	METHOD View( aRows, aHeaders, cTitle, lShow  )  
	
ENDCLASS

//	------------------------------------------------------- //

METHOD New( cDescription, cOperation ) CLASS WDO
   
   ::bError := nil 

RETU SELF 

//	------------------------------------------------------- //

METHOD SetError( cDescription, cOperation ) CLASS WDO

   LOCAL oErr

   hb_default( @cDescription, '' )
   hb_default( @cOperation,   '' )

   ::cError := cDescription

   oErr             := ErrorNew()
   oErr:subSystem   := 'WDO'
   oErr:subCode     := 500
   oErr:genCode     := EG_ARG
   oErr:severity    := ES_ERROR
   oErr:description := cDescription
   oErr:operation   := cOperation

   IF Valtype( ::bError ) == 'B'
      //  Pass Self as 2nd arg so pool-wide handlers can inspect the
      //  affected connection ({|oErr, oConn| ...}). Older single-arg
      //  handlers ({|oErr| ...}) still work -- Harbour ignores extras.
      RETU Eval( ::bError, oErr, Self )
   ENDIF

   IF ::lShowError
      Eval( ErrorBlock(), oErr )
      Break( oErr )
   ENDIF

RETU ::cError

//	------------------------------------------------------- //

METHOD View( aRows, aHeaders, cTitle ) CLASS WDO

   local n, j, nRows, cType, nFields, hRow, aRow
   local cHtml := '' 

   __defaultNIL( @aHeaders, {} )
   __defaultNIL( @cTitle, '' )   

   if valtype( aRows ) != 'A' .or. ( nRows := len(aRows) ) == 0
      retu ''
   endif    
   
   cType := valtype( aRows[1] )
   
   if cType != 'A' .and. cType != 'H'
      retu ''
   endif 

   
   // HEADERS 
   
      IF cType == 'H' 
      
            hRow     := aRows[1]
            nFields  := len( hRow )
            
         IF empty( aHeaders ) .or. len( aHeaders ) != nFields       
            
            aHeaders := {}
            
            FOR n := 1 to nFields 
               Aadd( aHeaders, HB_HKeyAt( hRow, n ) )
            NEXT 
         
         ENDIF 
         
      ELSE 
      
         aRow     := aRows[1]
         nFields  := len( aRow )   
         
         if len( aHeaders ) != nFields
            aHeaders := {}
         endif 
      
      ENDIF 
   
   
   // ---------------------------------------------
   
      BLOCK TO cHtml 
      <style>
         #wdo_table_title { text-align:center;font-size:18px;font-weight: bold; }
         #wdo_table thead { background-color: #425ecf;color: white;font-weight: bold;}
      </style>   
      ENDTEXT 
      
      cHtml += '<div>'
      
      if !empty( cTitle )
         cHtml += '<div id="wdo_table_title">' + cTitle + '</div>'
      endif 
      
      
      cHtml += '<table id="wdo_table" class="table table-hover ">'
      
      if !empty( aHeaders )
      
         cHtml += '<thead><tr>'
         
         FOR n := 1 TO nFields
         
            cHtml += '<td>' + aHeaders[n] + '</td>'
            
         NEXT
         
         cHtml += '</tr></thead>'   
      
      endif   
   
   
   // DATA...
   
      cHtml += '<tbody>'      
      
      IF cType == 'H' 
      
         FOR n := 1 to nRows 
         
            cHtml += '<tr>'
            
            FOR j := 1 to nFields

               cHtml += '<td>' + hb_CStr( HB_HValueAt( aRows[n], j ) ) + '</td>'
            
            NEXT
            
            cHtml += '</tr>'   
         
         NEXT            
      
      ELSE 
      
         FOR n := 1 to nRows 
         
            cHtml += '<tr>'
            
            FOR j := 1 to nFields

               cHtml += '<td>' + hb_CStr( aRows[n,j] ) + '</td>'
            
            NEXT
            
            cHtml += '</tr>'   
         
         NEXT         
      
      ENDIF 
      
   // ---------------------------------------------      
   
   cHtml += '</tbody>'   
   cHtml += '</table>'   
   cHtml += '</div>'   

RETU cHtml
//	------------------------------------------------------- //

function WDO_Version() ; retu WDO_VERSION

//	------------------------------------------------------- //
//  WDO loaded-drivers registry — driver name registers itself on
//  first successful Open(). Server banner reads this to show
//  "WDO Loaded" line after "RDD Default".
//	------------------------------------------------------- //

INIT PROCEDURE _WdoLoadedInit()
   s_mtxWdoLoaded := hb_mutexCreate()
   s_mtxWdoInfo   := hb_mutexCreate()
RETU

FUNCTION WDO_LoadedRegister( cDriver, cVersion )
   LOCAL cName := iif( Empty( cVersion ), cDriver, cDriver + ' ' + cVersion )
   hb_mutexLock( s_mtxWdoLoaded )
   s_hWdoLoaded[ Upper( cDriver ) ] := cName
   hb_mutexUnlock( s_mtxWdoLoaded )
RETU NIL

FUNCTION WDO_Loaded()
   LOCAL cResult := ""
   LOCAL cKey
   hb_mutexLock( s_mtxWdoLoaded )
   FOR EACH cKey IN hb_HKeys( s_hWdoLoaded )
      cResult += iif( Empty( cResult ), "", ", " ) + s_hWdoLoaded[ cKey ]
   NEXT
   hb_mutexUnlock( s_mtxWdoLoaded )
RETU cResult

//  ------------------------------------------------------- //
//  Extended info registry: free-form label -> value map.
//  WDO_InfoRegister is idempotent (same label overwrites). WDO_InfoList
//  returns a shallow copy so callers can iterate without holding the lock.
//  ------------------------------------------------------- //

FUNCTION WDO_InfoRegister( cLabel, cValue )
   IF Empty( cLabel )
      RETU NIL
   ENDIF
   hb_mutexLock( s_mtxWdoInfo )
   s_hWdoInfo[ cLabel ] := iif( cValue == NIL, "", hb_CStr( cValue ) )
   hb_mutexUnlock( s_mtxWdoInfo )
RETU NIL

FUNCTION WDO_InfoList()
   LOCAL hCopy := {=>}
   LOCAL cKey
   hb_mutexLock( s_mtxWdoInfo )
   FOR EACH cKey IN hb_HKeys( s_hWdoInfo )
      hCopy[ cKey ] := s_hWdoInfo[ cKey ]
   NEXT
   hb_mutexUnlock( s_mtxWdoInfo )
RETU hCopy

//	------------------------------------------------------- //
//  [G4] Multi-statement detector.
//
//  Returns .T. si cSql contiene un `;` que no sea trailing y que esté
//  fuera de literal '…', identificador "…" (PG), comentario -- … EOL,
//  comentario /* … */ y, si lDollarQuoted=.T., string $tag$…$tag$ (PG).
//  Un `;` final seguido solo de whitespace y comentarios se considera
//  terminador del statement único → NO multi.
//	------------------------------------------------------- //

FUNCTION WDO_IsMultiStatement( cSql, lDollarQuoted )

   LOCAL nLen, nPos, j, c, c2, cCh
   LOCAL nState       := 0     // 0=code, 1=sq, 2=dq, 3=line-cmt, 4=blk-cmt, 5=dollar
   LOCAL cDollarTag   := ""
   LOCAL lTagOk

   IF cSql == NIL .OR. Empty( cSql ) ; RETU .F. ; ENDIF
   hb_default( @lDollarQuoted, .F. )

   nLen := Len( cSql )
   nPos := 1
   DO WHILE nPos <= nLen
      c  := SubStr( cSql, nPos, 1 )
      c2 := iif( nPos < nLen, SubStr( cSql, nPos + 1, 1 ), "" )

      DO CASE
      CASE nState == 0
         DO CASE
         CASE c == "'"                             ; nState := 1
         CASE c == '"'                             ; nState := 2
         CASE c == "-" .AND. c2 == "-"             ; nState := 3 ; nPos++
         CASE c == "/" .AND. c2 == "*"             ; nState := 4 ; nPos++
         CASE lDollarQuoted .AND. c == "$"
            //  Buscar tag $[tag]$ con tag ∈ [A-Za-z0-9_]*
            j      := nPos + 1
            lTagOk := .F.
            DO WHILE j <= nLen
               cCh := SubStr( cSql, j, 1 )
               IF cCh == "$"
                  lTagOk := .T.
                  EXIT
               ENDIF
               IF !( cCh $ "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_" )
                  EXIT
               ENDIF
               j++
            ENDDO
            IF lTagOk
               cDollarTag := SubStr( cSql, nPos, j - nPos + 1 )
               nState     := 5
               nPos       := j
            ENDIF
         CASE c == ";"
            IF _WdoTrailingBlank( cSql, nPos + 1 )
               RETU .F.
            ENDIF
            RETU .T.
         ENDCASE

      CASE nState == 1
         IF c == "'"
            IF c2 == "'" ; nPos++ ; ELSE ; nState := 0 ; ENDIF
         ENDIF

      CASE nState == 2
         IF c == '"'
            IF c2 == '"' ; nPos++ ; ELSE ; nState := 0 ; ENDIF
         ENDIF

      CASE nState == 3
         IF c == Chr( 10 ) ; nState := 0 ; ENDIF

      CASE nState == 4
         IF c == "*" .AND. c2 == "/" ; nState := 0 ; nPos++ ; ENDIF

      CASE nState == 5
         IF c == "$" .AND. SubStr( cSql, nPos, Len( cDollarTag ) ) == cDollarTag
            nPos  += Len( cDollarTag ) - 1
            nState := 0
         ENDIF

      ENDCASE

      nPos++
   ENDDO

RETU .F.

//  Devuelve .T. si desde nFrom hasta el final solo hay whitespace,
//  más `;` aislados y comentarios.
STATIC FUNCTION _WdoTrailingBlank( cSql, nFrom )

   LOCAL nLen := Len( cSql )
   LOCAL nPos := nFrom
   LOCAL c, c2, nEol

   DO WHILE nPos <= nLen
      c  := SubStr( cSql, nPos, 1 )
      c2 := iif( nPos < nLen, SubStr( cSql, nPos + 1, 1 ), "" )

      DO CASE
      CASE c $ " " + Chr( 9 ) + Chr( 10 ) + Chr( 13 ) + ";"
         //  whitespace / terminadores extra
      CASE c == "-" .AND. c2 == "-"
         nEol := hb_At( Chr( 10 ), cSql, nPos )
         IF nEol == 0 ; RETU .T. ; ENDIF
         nPos := nEol
      CASE c == "/" .AND. c2 == "*"
         nEol := hb_At( "*/", cSql, nPos )
         IF nEol == 0 ; RETU .T. ; ENDIF
         nPos := nEol + 1
      OTHERWISE
         RETU .F.
      ENDCASE
      nPos++
   ENDDO

RETU .T.

//	------------------------------------------------------- //
//  [G14] WDO_MaskSqlLiterals — enmascara literales SQL
//  para exposición en logs/metrics (top-slow, _d("WDO ...")).
//
//  Reemplaza:
//    'string'   -> '?'        (respeta escape '' dentro)
//    "str"      -> "?"        (identificador PG — también)
//    123456789  -> <N>        (números de >= 5 dígitos; IDs cortos OK)
//    0.123456   -> <N>        (decimales largos también)
//
//  Palabras clave, identificadores cortos y la estructura del SQL
//  se conservan intactos — útil para correlacionar queries sin
//  filtrar PII / passwords / API keys incrustadas en los literales.
//
//  Ejemplo:
//    WDO_MaskSqlLiterals( "SELECT * FROM u WHERE pass='s3cr3t' AND id=42" )
//     -> "SELECT * FROM u WHERE pass='?' AND id=42"
//    WDO_MaskSqlLiterals( "UPDATE l SET tok='abc' WHERE n=12345678901" )
//     -> "UPDATE l SET tok='?' WHERE n=<N>"
//	------------------------------------------------------- //
FUNCTION WDO_MaskSqlLiterals( cSql )

   LOCAL nLen, nPos, c, c2, cOut, nStart, nDigits

   IF ! HB_ISSTRING( cSql ) .OR. Empty( cSql )
      RETU cSql
   ENDIF

   nLen := Len( cSql )
   nPos := 1
   cOut := ""

   DO WHILE nPos <= nLen
      c  := SubStr( cSql, nPos, 1 )
      c2 := iif( nPos < nLen, SubStr( cSql, nPos + 1, 1 ), "" )

      DO CASE
      CASE c == "'"
         //  Literal 'string' con escape '' (doble comilla). Buscar cierre.
         cOut += "'?'"
         nPos++
         DO WHILE nPos <= nLen
            IF SubStr( cSql, nPos, 1 ) == "'"
               IF nPos < nLen .AND. SubStr( cSql, nPos + 1, 1 ) == "'"
                  nPos += 2
                  LOOP
               ENDIF
               nPos++
               EXIT
            ENDIF
            nPos++
         ENDDO

      CASE c == '"'
         //  Identificador PG "name" con escape "". Dejamos comillas pero
         //  masking dentro para no filtrar nombres sensibles largos.
         cOut += '"?"'
         nPos++
         DO WHILE nPos <= nLen
            IF SubStr( cSql, nPos, 1 ) == '"'
               IF nPos < nLen .AND. SubStr( cSql, nPos + 1, 1 ) == '"'
                  nPos += 2
                  LOOP
               ENDIF
               nPos++
               EXIT
            ENDIF
            nPos++
         ENDDO

      CASE c == "-" .AND. c2 == "-"
         //  Comentario línea — preservar literal.
         nStart := nPos
         DO WHILE nPos <= nLen .AND. ! ( SubStr( cSql, nPos, 1 ) == Chr( 10 ) )
            nPos++
         ENDDO
         cOut += SubStr( cSql, nStart, nPos - nStart )

      CASE c == "/" .AND. c2 == "*"
         //  Comentario bloque — preservar literal.
         nStart := nPos
         nPos += 2
         DO WHILE nPos < nLen
            IF SubStr( cSql, nPos, 2 ) == "*/"
               nPos += 2
               EXIT
            ENDIF
            nPos++
         ENDDO
         cOut += SubStr( cSql, nStart, nPos - nStart )

      CASE ( c >= "0" .AND. c <= "9" ) .OR. ;
           ( c == "." .AND. c2 >= "0" .AND. c2 <= "9" )
         //  Número entero o decimal. Si >= 5 dígitos o es decimal largo,
         //  reemplazar por <N>. IDs cortos (1-4 dígitos) se conservan
         //  — útil para correlación sin filtrar PKs largos ni timestamps.
         nStart  := nPos
         nDigits := 0
         DO WHILE nPos <= nLen
            c := SubStr( cSql, nPos, 1 )
            IF ( c >= "0" .AND. c <= "9" ) .OR. c == "."
               IF c != "."
                  nDigits++
               ENDIF
               nPos++
               LOOP
            ENDIF
            EXIT
         ENDDO
         IF nDigits >= 5
            cOut += "<N>"
         ELSE
            cOut += SubStr( cSql, nStart, nPos - nStart )
         ENDIF

      OTHERWISE
         cOut += c
         nPos++
      ENDCASE
   ENDDO

RETU cOut

//	------------------------------------------------------- //
//  [G14] Getter/setter del cap de FetchAll.
//	------------------------------------------------------- //
FUNCTION WDO_FetchMaxRows()
RETU s_nFetchMaxRows

FUNCTION WDO_SetFetchMaxRows( nMax )

   LOCAL nPrev := s_nFetchMaxRows

   IF HB_ISNUMERIC( nMax ) .AND. nMax >= 0
      s_nFetchMaxRows := Int( nMax )
   ENDIF

RETU nPrev

//	------------------------------------------------------- //
//  [G14] WARN único cuando FetchAll trunca. cDriver = "MySQL" |
//  "PG" | "SQLite3" | "MySQL(bin)". cSqlHint se enmascara aquí
//  para no filtrar literales en el log.
//	------------------------------------------------------- //
FUNCTION WDO_FetchMaxRowsWarn( cDriver, nMax, nReturned, cSqlHint )

   __defaultNIL( @cDriver,   "WDO" )
   __defaultNIL( @cSqlHint,  "" )

   _d( "WDO_FetchMaxRows[" + cDriver + "]: FetchAll capped at " + ;
       hb_NToS( nMax ) + " rows (returned " + hb_NToS( nReturned ) + ")" + ;
       iif( Empty( cSqlHint ), "", " sql=" + WDO_MaskSqlLiterals( cSqlHint ) ) )

RETU NIL

//	------------------------------------------------------- //
//  [G10] Clamp pool_size / timeout_ms. hix.json es texto libre
//  → un `"pool_size": 10000` puede petar el servidor (20 drivers
//  × 10000 conns), y un `"timeout_ms": 10` deja al worker sin
//  margen para recuperarse de una transacción viva. Centralizado
//  en wdo.prg para que tests + drivers compartan la misma puerta.
//	------------------------------------------------------- //
#define WDO_POOL_MIN_SIZE         1
#define WDO_POOL_MAX_SIZE         100
#define WDO_POOL_MIN_TIMEOUT_MS   100
#define WDO_POOL_MAX_TIMEOUT_MS   60000


FUNCTION WDO_ClampPoolSize( nSize, cDriver )

   LOCAL nIn

   __defaultNIL( @cDriver, "WDO" )

   IF ! HB_ISNUMERIC( nSize )
      _d( "WDO_ClampPoolSize[" + cDriver + "]: non-numeric pool_size, " + ;
          "using default " + hb_NToS( WDO_POOL_MIN_SIZE ) )
      RETU WDO_POOL_MIN_SIZE
   ENDIF

   nIn := Int( nSize )

   IF nIn < WDO_POOL_MIN_SIZE
      _d( "WDO_ClampPoolSize[" + cDriver + "]: pool_size=" + hb_NToS( nIn ) + ;
          " below min, clamped to " + hb_NToS( WDO_POOL_MIN_SIZE ) )
      RETU WDO_POOL_MIN_SIZE
   ENDIF

   IF nIn > WDO_POOL_MAX_SIZE
      _d( "WDO_ClampPoolSize[" + cDriver + "]: pool_size=" + hb_NToS( nIn ) + ;
          " above max, clamped to " + hb_NToS( WDO_POOL_MAX_SIZE ) )
      RETU WDO_POOL_MAX_SIZE
   ENDIF

RETU nIn


FUNCTION WDO_ClampPoolTimeout( nTimeoutMs, cDriver )

   LOCAL nIn

   __defaultNIL( @cDriver, "WDO" )

   IF ! HB_ISNUMERIC( nTimeoutMs )
      _d( "WDO_ClampPoolTimeout[" + cDriver + "]: non-numeric timeout_ms, " + ;
          "using " + hb_NToS( WDO_POOL_MIN_TIMEOUT_MS ) )
      RETU WDO_POOL_MIN_TIMEOUT_MS
   ENDIF

   nIn := Int( nTimeoutMs )

   IF nIn < WDO_POOL_MIN_TIMEOUT_MS
      _d( "WDO_ClampPoolTimeout[" + cDriver + "]: timeout_ms=" + hb_NToS( nIn ) + ;
          " below min, clamped to " + hb_NToS( WDO_POOL_MIN_TIMEOUT_MS ) )
      RETU WDO_POOL_MIN_TIMEOUT_MS
   ENDIF

   IF nIn > WDO_POOL_MAX_TIMEOUT_MS
      _d( "WDO_ClampPoolTimeout[" + cDriver + "]: timeout_ms=" + hb_NToS( nIn ) + ;
          " above max, clamped to " + hb_NToS( WDO_POOL_MAX_TIMEOUT_MS ) )
      RETU WDO_POOL_MAX_TIMEOUT_MS
   ENDIF

RETU nIn

//	------------------------------------------------------- //
//  [G17] WDO_IsInteractive() -- .T. si stdin está adjunto a un TTY
//  interactivo. Comprueba en orden:
//    1. getenv("HIX_NO_WAIT_KEY") -- si está definido (cualquier valor),
//       fuerza modo no-interactivo (override explícito para CI/Docker).
//    2. getenv("HIX_INTERACTIVE") = "1"/"yes"/"true" -- force on.
//    3. hb_FIsDevice( stdin ) -- defecto natural del runtime.
//	------------------------------------------------------- //

FUNCTION WDO_IsInteractive()

   LOCAL cForceOff := hb_GetEnv( "HIX_NO_WAIT_KEY" )
   LOCAL cForceOn  := Upper( AllTrim( hb_GetEnv( "HIX_INTERACTIVE" ) ) )

   IF ! Empty( cForceOff )
      RETU .F.
   ENDIF

   IF cForceOn == "1" .OR. cForceOn == "YES" .OR. cForceOn == "TRUE"
      RETU .T.
   ENDIF

RETU hb_FIsDevice( hb_GetStdIn() )

//	------------------------------------------------------- //
//  [G17] WDO_AbortStartup( cFirst, cSecond )
//
//  Imprime cFirst y (opcional) cSecond a stdout, espera tecla sólo
//  si el proceso corre en una TTY interactiva, y hace QUIT con
//  ErrorLevel=1. Centraliza el patrón "Press any key to exit" + Inkey
//  que antes colgaba procesos service/Docker/CI indefinidamente.
//  Reemplaza los Inkey(0) cegatos de arranque en WDO_InitPoolsFromConfig
//  y _WdoMySqlReportDown.
//	------------------------------------------------------- //

FUNCTION WDO_AbortStartup( cFirst, cSecond )

   __defaultNIL( @cSecond, NIL )

   OutStd( cFirst + hb_eol() )
   IF cSecond != NIL
      OutStd( cSecond + hb_eol() )
   ENDIF

   IF WDO_IsInteractive()
      OutStd( "Press any key to exit..." + hb_eol() )
      Inkey( 0 )
   ELSE
      _d( "WDO_AbortStartup: non-interactive stdin, skipping key wait" )
   ENDIF

   ErrorLevel( 1 )
   QUIT

RETU NIL

