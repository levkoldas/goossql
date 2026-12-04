#include "shell.h"
#include <ctype.h>
#include <stdlib.h>
#include <string.h>

/* Mirrors specification section 9 and src/lexer.goose: doubled SQL quotes,
 * non-nesting block comments. Only CREATE TRIGGER owns BEGIN/END semicolons;
 * CASE/END belongs to an expression, not the trigger terminator. One forward
 * maximal-munch scan, O(bytes), bounded by the library's SQL byte limit. */
typedef struct {
    int first, words, trigger, body, cases, depth, significant;
    char word[16];
    size_t word_bytes;
} scan;
static void word_end(scan *s)
{
    if (!s->word_bytes) return;
    s->word[s->word_bytes < sizeof s->word ? s->word_bytes : sizeof s->word-1] = 0;
    if (s->words == 0) s->first = strcmp(s->word,"CREATE") == 0;
    if (s->words == 1 && s->first && strcmp(s->word,"TRIGGER") == 0) s->trigger = 1;
    s->words++;
    if (s->trigger) {
        if (!strcmp(s->word,"CASE")) s->cases++;
        else if (!strcmp(s->word,"END")) {
            if (s->cases) s->cases--;
            else if (s->body && !s->depth) s->body = 0;
        } else if (!strcmp(s->word,"BEGIN") && !s->depth && !s->cases) s->body = 1;
    }
    s->word_bytes = 0;
}
static int append(char *sql, size_t *n, int c)
{
    if (*n == SH_SQL_MAX) {
        fputs("shell: statement/command exceeds 1048576 bytes\n",stderr);
        return SH_RESOURCE;
    }
    sql[(*n)++] = (char)c;
    return 0;
}
int sh_split(FILE *input, void *context, sh_statement_fn statement, sh_command_fn command, const int *quit)
{
    char *sql = malloc(SH_SQL_MAX+1);
    if (!sql) return SH_RESOURCE;
    size_t n = 0;
    scan s = {0};
    int state = 0, line_start = 1, result = 0, c;
    /* states: normal, single quote, double quote, line comment, block comment */
    while ((!quit || !*quit) && (c = fgetc(input)) != EOF) {
        if (!state && line_start && !s.significant && c == '.') {
            if (!sh_utf8((const unsigned char *)sql,n)) { fputs("shell: invalid UTF-8 in script\n",stderr); result=SH_SQL; break; }
            n = 0;
            do {
                if ((result = append(sql,&n,c))) break;
                if (!c) { fputs("shell: NUL in dot command\n",stderr); result=SH_USAGE; break; }
                c = fgetc(input);
            } while (c != EOF && c != '\n');
            if (result) break;
            if (!sh_utf8((const unsigned char *)sql,n)) { fputs("shell: invalid UTF-8 in dot command\n",stderr); result=SH_USAGE; break; }
            sql[n] = 0;
            if (!command) { fputs("shell: dot commands are not SQL\n",stderr); result=SH_USAGE; }
            else result = command(context,sql);
            if (result) break;
            n = 0; memset(&s,0,sizeof s); line_start = 1;
            continue;
        }
        if ((result = append(sql,&n,c))) break;
        if (c == 0) { fputs("shell: NUL in script\n",stderr); result = SH_DATA; break; }
        int was_line_start = line_start;
        line_start = c == '\n' || (was_line_start && (c == ' ' || c == '\t' || c == '\r'));
        if (state == 3) { if (c == '\n') state = 0; continue; }
        if (state == 4) {
            if (c == '*') {
                int next = fgetc(input);
                if (next == '/') { result = append(sql,&n,next); state = 0; }
                else if (next != EOF) ungetc(next,input);
                if (result) break;
            }
            continue;
        }
        if (state == 1 || state == 2) {
            int quote = state == 1 ? '\'' : '"';
            if (c == quote) {
                int next = fgetc(input);
                if (next == quote) result = append(sql,&n,next);
                else { state = 0; if (next != EOF) ungetc(next,input); }
                if (result) break;
            }
            continue;
        }
        if (isalpha((unsigned char)c) || c == '_' || (s.word_bytes && isdigit((unsigned char)c))) {
            if (s.word_bytes < sizeof s.word-1) s.word[s.word_bytes] = (char)toupper((unsigned char)c);
            if (s.word_bytes < sizeof s.word) s.word_bytes++;
            s.significant = 1;
            continue;
        }
        word_end(&s);
        if (c == '-' || c == '/') {
            int next = fgetc(input);
            if ((c == '-' && next == '-') || (c == '/' && next == '*')) {
                result = append(sql,&n,next); state = c == '-' ? 3 : 4;
                if (result) break;
                continue;
            }
            if (next != EOF) ungetc(next,input);
        }
        if (c == '\'' || c == '"') { state = c == '\'' ? 1 : 2; s.significant = 1; s.words++; }
        else if (c == '(') { s.depth++; s.significant = 1; }
        else if (c == ')') { if (s.depth) s.depth--; s.significant = 1; }
        else if (c == ';' && !s.depth && !s.body) {
            if (s.significant) {
                if (!sh_utf8((const unsigned char *)sql,n)) result=SH_SQL;
                else result = statement(context,sql,n);
            }
            n = 0; memset(&s,0,sizeof s);
            if (result) break;
        } else if (!isspace((unsigned char)c)) s.significant = 1;
    }
    if (!result && ferror(input)) { perror("shell: script read"); result = SH_IO; }
    if (!result && (!quit || !*quit)) {
        word_end(&s);
        if (!sh_utf8((const unsigned char *)sql,n)) { fputs("shell: invalid UTF-8 in script\n",stderr); result=SH_SQL; }
        else if (state == 1 || state == 2 || state == 4 || s.body || s.depth) {
            fputs("shell: unterminated quote, comment, trigger or parentheses\n",stderr);
            result = SH_SQL;
        } else if (s.significant) result = statement(context,sql,n);
    }
    free(sql);
    return result;
}
