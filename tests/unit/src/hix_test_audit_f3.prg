/*-----------------------------------------------------------
  File ......: hix_test_audit_f3.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F3 — "Multipart:
               boundary dentro del archivo inyecta partes falsas".

               Fix v2.5.52:
                 1) hix_multipart.prg — el parser exige que el
                    delimitador legitimo sea "CRLF--boundary". Solo
                    se acepta "--boundary" sin CRLF previo cuando
                    esta en la primera posicion del body (RFC 2046
                    5.1.1 first encapsulation).
                 2) hix_request.prg — primera parte gana para el
                    hFormBody. Antes last-wins permitia inyectar un
                    segundo campo "role" que sobrescribia el valor.

               Invariantes:
                 1) "--boundary" dentro de la data (sin CRLF) NO corta.
                 2) "CRLF--boundary" delimita la parte correctamente.
                 3) Primera parte con el mismo "name" gana.
                 4) Primer boundary al inicio del body funciona.
                 5) "--boundary--" cierra el multipart.
                 6) Multipart con cuerpo vacio => array vacio.

  Usage      : ./app.exe --cli Audit/F3
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"

#define CRLF  ( Chr( 13 ) + Chr( 10 ) )


FUNCTION HIX_TestAuditF3_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeF3( hCtx, "F3.boundary.inside.file.data", {|| _F3_BoundaryInFile( hCtx )  } )
      _SafeF3( hCtx, "F3.strict.crlf.delimiter",    {|| _F3_StrictCrlf( hCtx )       } )
      _SafeF3( hCtx, "F3.first.boundary.no.crlf",   {|| _F3_FirstNoCrlf( hCtx )      } )
      _SafeF3( hCtx, "F3.closing.boundary",         {|| _F3_Closing( hCtx )          } )
      _SafeF3( hCtx, "F3.empty.body.returns.empty", {|| _F3_Empty( hCtx )            } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF3( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F3_BoundaryInFile — "--boundary" dentro del data (sin CRLF)
// NO debe partir la parte. El fichero mantiene el payload intacto.
// ============================================================
STATIC PROCEDURE _F3_BoundaryInFile( hCtx )

   LOCAL cB := "X"
   LOCAL cBody, aParts
   LOCAL cEvilData := "innocent--" + "X" + "more"   // '--X' sin CRLF previo

   cBody := "--" + cB + CRLF + ;
            'Content-Disposition: form-data; name="file"; filename="a.txt"' + CRLF + ;
            "Content-Type: text/plain" + CRLF + CRLF + ;
            cEvilData + CRLF + ;
            "--" + cB + "--" + CRLF

   aParts := HIX_ParseMultipart( cBody, cB )

   HixTU_Check( hCtx, Len( aParts ) == 1, ;
      "F3: '--boundary' sin CRLF dentro de data NO parte la seccion", ;
      1, Len( aParts ) )

   IF Len( aParts ) == 1
      HixTU_Check( hCtx, aParts[ 1 ][ "data" ] == cEvilData, ;
         "F3: data de la parte intacta", cEvilData, aParts[ 1 ][ "data" ] )
   ENDIF

RETURN


// ============================================================
// _F3_StrictCrlf — delimitador legitimo CRLF--boundary parte 2 secciones
// ============================================================
STATIC PROCEDURE _F3_StrictCrlf( hCtx )

   LOCAL cB := "BND"
   LOCAL cBody, aParts

   cBody := "--" + cB + CRLF + ;
            'Content-Disposition: form-data; name="a"' + CRLF + CRLF + ;
            "value-a" + CRLF + ;
            "--" + cB + CRLF + ;
            'Content-Disposition: form-data; name="b"' + CRLF + CRLF + ;
            "value-b" + CRLF + ;
            "--" + cB + "--" + CRLF

   aParts := HIX_ParseMultipart( cBody, cB )

   HixTU_Check( hCtx, Len( aParts ) == 2, ;
      "F3: dos partes legitimas reconocidas", 2, Len( aParts ) )

   IF Len( aParts ) == 2
      HixTU_Check( hCtx, aParts[ 1 ][ "data" ] == "value-a", ;
         "F3: primera parte = value-a", "value-a", aParts[ 1 ][ "data" ] )
      HixTU_Check( hCtx, aParts[ 2 ][ "data" ] == "value-b", ;
         "F3: segunda parte = value-b", "value-b", aParts[ 2 ][ "data" ] )
   ENDIF

RETURN


// ============================================================
// _F3_FirstNoCrlf — primer boundary al inicio sin CRLF previo
// RFC 2046 5.1.1 lo acepta ("first encapsulation").
// ============================================================
STATIC PROCEDURE _F3_FirstNoCrlf( hCtx )

   LOCAL cB := "Z"
   LOCAL cBody, aParts

   cBody := "--" + cB + CRLF + ;
            'Content-Disposition: form-data; name="n"' + CRLF + CRLF + ;
            "v" + CRLF + ;
            "--" + cB + "--" + CRLF

   aParts := HIX_ParseMultipart( cBody, cB )

   HixTU_Check( hCtx, Len( aParts ) == 1, ;
      "F3: primer boundary al inicio sin CRLF previo funciona", ;
      1, Len( aParts ) )

RETURN


// ============================================================
// _F3_Closing — "--boundary--" cierra el multipart
// ============================================================
STATIC PROCEDURE _F3_Closing( hCtx )

   LOCAL cB := "C"
   LOCAL cBody, aParts

   cBody := "--" + cB + CRLF + ;
            'Content-Disposition: form-data; name="a"' + CRLF + CRLF + ;
            "1" + CRLF + ;
            "--" + cB + "--" + "trailing-garbage"

   aParts := HIX_ParseMultipart( cBody, cB )

   HixTU_Check( hCtx, Len( aParts ) == 1, ;
      "F3: '--boundary--' detiene parsing (garbage trailing ignorado)", ;
      1, Len( aParts ) )

RETURN


// ============================================================
// _F3_Empty — body vacio => array vacio (no excepcion)
// ============================================================
STATIC PROCEDURE _F3_Empty( hCtx )

   LOCAL aParts := HIX_ParseMultipart( "", "X" )

   HixTU_Check( hCtx, ValType( aParts ) == "A" .AND. Len( aParts ) == 0, ;
      "F3: body vacio devuelve array vacio sin excepcion", ;
      "{} len 0", "A len " + hb_NToS( Len( aParts ) ) )

RETURN
