/*-----------------------------------------------------------
  File ......: hix_test_audit_f2.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding F2 — "salida cruda
               por omision" (default-unsafe output in validator
               DataFields and nl2br sanitizer).

               Fix v2.5.51:
                 1) THixValidator:Make() — the "field" marker now
                    applies UHtmlEncode (default-safe). "escapedfield"
                    stays as alias for backward compat. New explicit
                    "rawfield" marker is the opt-in for raw HTML.
                 2) hix_val_sanitize.prg nl2br — escape BEFORE injecting
                    <br>. Previously user HTML in the input flowed
                    through verbatim ("<img onerror=1>\nX" -> XSS).

               Invariantes:
                 1) field  marker => UHtmlEncode (default-safe).
                 2) escapedfield marker => UHtmlEncode (alias).
                 3) rawfield marker => raw value (explicit opt-in).
                 4) nl2br("<x>") => "&lt;x&gt;" (no <x>).
                 5) nl2br("a\nb") => "a<br>b".
                 6) nl2br("<x>\n<y>") => "&lt;x&gt;<br>&lt;y&gt;".

  Usage      : ./app.exe --cli Audit/F2
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditF2_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeF2( hCtx, "F2.field.default.escapes",    {|| _F2_FieldDefault( hCtx )     } )
      _SafeF2( hCtx, "F2.escapedfield.alias",       {|| _F2_EscapedFieldAlias( hCtx )} )
      _SafeF2( hCtx, "F2.rawfield.explicit",        {|| _F2_RawFieldExplicit( hCtx ) } )
      _SafeF2( hCtx, "F2.field.html.injection",     {|| _F2_FieldInjection( hCtx )   } )
      _SafeF2( hCtx, "F2.nl2br.escapes.html",       {|| _F2_Nl2brEscapes( hCtx )     } )
      _SafeF2( hCtx, "F2.nl2br.newline.to.br",      {|| _F2_Nl2brNewline( hCtx )     } )
      _SafeF2( hCtx, "F2.nl2br.combined",           {|| _F2_Nl2brCombined( hCtx )    } )
   FINALLY
      HIX_MetricsClose()
   END

RETURN hCtx


STATIC PROCEDURE _SafeF2( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


// ============================================================
// _F2_FieldDefault — marker "field" aplica UHtmlEncode
// ============================================================
STATIC PROCEDURE _F2_FieldDefault( hCtx )

   LOCAL oVal := THixValidator():New( ;
      { "name" => "required|string|field" } )
   LOCAL lOk := oVal:Make( { "name" => "<img src=x onerror=1>" } )

   HixTU_Check( hCtx, lOk, ;
      "F2: validator.Make con marker 'field' pasa", .T., lOk )

   HixTU_Check( hCtx, oVal:DataFields()[ "name" ] == "&lt;img src=x onerror=1&gt;", ;
      "F2: 'field' default escapa HTML", ;
      "&lt;img src=x onerror=1&gt;", oVal:DataFields()[ "name" ] )

RETURN


// ============================================================
// _F2_EscapedFieldAlias — "escapedfield" sigue escapando igual
// ============================================================
STATIC PROCEDURE _F2_EscapedFieldAlias( hCtx )

   LOCAL oVal := THixValidator():New( ;
      { "bio" => "required|string|escapedfield" } )

   oVal:Make( { "bio" => "<b>bold</b>" } )

   HixTU_Check( hCtx, oVal:DataFields()[ "bio" ] == "&lt;b&gt;bold&lt;/b&gt;", ;
      "F2: 'escapedfield' alias = UHtmlEncode", ;
      "&lt;b&gt;bold&lt;/b&gt;", oVal:DataFields()[ "bio" ] )

RETURN


// ============================================================
// _F2_RawFieldExplicit — "rawfield" opt-in para HTML sin escape
// ============================================================
STATIC PROCEDURE _F2_RawFieldExplicit( hCtx )

   LOCAL oVal := THixValidator():New( ;
      { "html" => "required|string|rawfield" } )

   oVal:Make( { "html" => "<p>safe</p>" } )

   HixTU_Check( hCtx, oVal:DataFields()[ "html" ] == "<p>safe</p>", ;
      "F2: 'rawfield' deja el valor crudo (opt-in explicito)", ;
      "<p>safe</p>", oVal:DataFields()[ "html" ] )

RETURN


// ============================================================
// _F2_FieldInjection — XSS clasico escapado por default
// ============================================================
STATIC PROCEDURE _F2_FieldInjection( hCtx )

   LOCAL cPayload := "<script>alert(1)</script>"
   LOCAL oVal := THixValidator():New( ;
      { "msg" => "required|string|field" } )

   oVal:Make( { "msg" => cPayload } )

   HixTU_Check( hCtx, !( "<script>" $ oVal:DataFields()[ "msg" ] ), ;
      "F2: XSS payload escapado (no '<script>' raw en DataFields)", ;
      ".T. (escapado)", ValType( oVal:DataFields()[ "msg" ] ) )

   HixTU_Check( hCtx, "&lt;script&gt;" $ oVal:DataFields()[ "msg" ], ;
      "F2: '&lt;script&gt;' aparece escapado", ".T.", ;
      oVal:DataFields()[ "msg" ] )

RETURN


// ============================================================
// _F2_Nl2brEscapes — nl2br aplica UHtmlEncode primero
// ============================================================
STATIC PROCEDURE _F2_Nl2brEscapes( hCtx )

   LOCAL cOut := HIX_ValSanitize( "nl2br", "<img onerror=1>" )

   HixTU_Check( hCtx, cOut == "&lt;img onerror=1&gt;", ;
      "F2: nl2br sin newlines => UHtmlEncode(value)", ;
      "&lt;img onerror=1&gt;", cOut )

RETURN


// ============================================================
// _F2_Nl2brNewline — \n sigue convirtiendose en <br>
// ============================================================
STATIC PROCEDURE _F2_Nl2brNewline( hCtx )

   LOCAL cOut := HIX_ValSanitize( "nl2br", "a" + Chr( 10 ) + "b" )

   HixTU_Check( hCtx, cOut == "a<br>b", ;
      "F2: nl2br inserta <br> en \n (sin HTML en input)", ;
      "a<br>b", cOut )

RETURN


// ============================================================
// _F2_Nl2brCombined — HTML + newline: escape primero, <br> despues
// ============================================================
STATIC PROCEDURE _F2_Nl2brCombined( hCtx )

   LOCAL cOut := HIX_ValSanitize( "nl2br", "<x>" + Chr( 10 ) + "<y>" )

   HixTU_Check( hCtx, cOut == "&lt;x&gt;<br>&lt;y&gt;", ;
      "F2: nl2br escapa HTML y luego inyecta <br>", ;
      "&lt;x&gt;<br>&lt;y&gt;", cOut )

RETURN
