/*
 * This file is part of mpv.
 *
 * mpv is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * mpv is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with mpv.  If not, see <http://www.gnu.org/licenses/>.
 */

#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>

#include "common/common.h"
#include "common/msg.h"
#include "misc/bstr.h"
#include "options/options.h"
#include "sd.h"

struct furigana_priv {
    struct mp_log *log;
    char *command;
    char **args;
    int offset;
    bool use_pinyin;
    bool use_furigana;
    char *lang_hint;
};

static void destruct_priv(void *p)
{
    struct furigana_priv *priv = p;
    talloc_free(priv->command);
    talloc_free(priv->args);
    talloc_free(priv->lang_hint);
}

static char *run_text_analysis(struct furigana_priv *priv, const char *text)
{
    if (!priv->command)
        return NULL;

    int pipe_in[2], pipe_out[2];
    if (pipe(pipe_in) < 0 || pipe(pipe_out) < 0) {
        mp_err(priv->log, "Failed to create pipes\n");
        return NULL;
    }

    pid_t pid = fork();
    if (pid < 0) {
        mp_err(priv->log, "Failed to fork\n");
        close(pipe_in[0]); close(pipe_in[1]);
        close(pipe_out[0]); close(pipe_out[1]);
        return NULL;
    }

    if (pid == 0) {
        // Child process
        close(pipe_in[1]);
        close(pipe_out[0]);
        dup2(pipe_in[0], STDIN_FILENO);
        dup2(pipe_out[1], STDOUT_FILENO);
        close(pipe_in[0]);
        close(pipe_out[1]);

        execvp(priv->command, priv->args);
        _exit(127);
    }

    // Parent process
    close(pipe_in[0]);
    close(pipe_out[1]);

    // Write input text
    write(pipe_in[1], text, strlen(text));
    close(pipe_in[1]);

    // Read output
    char *output = NULL;
    size_t output_size = 0;
    char buf[4096];
    ssize_t n;
    while ((n = read(pipe_out[0], buf, sizeof(buf))) > 0) {
        output = talloc_realloc(priv, output, char, output_size + n + 1);
        memcpy(output + output_size, buf, n);
        output_size += n;
    }
    close(pipe_out[0]);

    int status;
    waitpid(pid, &status, 0);

    if (!output || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        talloc_free(output);
        return NULL;
    }

    output[output_size] = '\0';
    return output;
}

static char *add_furigana_ass(struct furigana_priv *priv, const char *text, const char *reading)
{
    // Convert text with reading to ASS ruby format
    // Format: {\r<ruby><rb>text</rb><rt>reading</rt></ruby>}
    // For ASS, we use inline formatting: text{\r\pos(...)reading} or {\t} tags
    // Best approach: use ASS \ruby tag (requires libass 0.17+)
    // \ruby{<rb>base</rb><rt>ruby</rt>}

    if (!reading || !reading[0])
        return talloc_strdup(priv, text);

    // Simple approach: wrap each character with ruby annotation
    // This is a simplified version - real implementation would need proper alignment
    char *result = talloc_strdup(priv, "");
    const char *t = text;
    const char *r = reading;

    while (*t && *r) {
        int t_bytes = 1;
        if ((*t & 0x80)) {
            if ((*t & 0xE0) == 0xC0) t_bytes = 2;
            else if ((*t & 0xF0) == 0xE0) t_bytes = 3;
            else if ((*t & 0xF8) == 0xF0) t_bytes = 4;
        }

        int r_bytes = 1;
        if ((*r & 0x80)) {
            if ((*r & 0xE0) == 0xC0) r_bytes = 2;
            else if ((*r & 0xF0) == 0xE0) r_bytes = 3;
            else if ((*r & 0xF8) == 0xF0) r_bytes = 4;
        }

        char *base = talloc_strndup(priv, t, t_bytes);
        char *ruby = talloc_strndup(priv, r, r_bytes);

        char *ruby_tag = talloc_asprintf(priv, "{\\ruby{%s|%s}}", base, ruby);
        result = talloc_asprintf_append(result, "%s", ruby_tag);

        t += t_bytes;
        r += r_bytes;
    }

    // Append remaining text
    if (*t) {
        result = talloc_asprintf_append(result, "%s", t);
    }

    return result;
}

static char *add_pinyin_ass(struct furigana_priv *priv, const char *text, const char *pinyin)
{
    if (!pinyin || !pinyin[0])
        return talloc_strdup(priv, text);

    // Add pinyin as ruby text above characters
    // Format: {\ruby{<rb>char</rb><rt>pinyin</rt>}}
    char *result = talloc_strdup(priv, "");
    const char *t = text;
    const char *p = pinyin;

    while (*t) {
        int t_bytes = 1;
        if ((*t & 0x80)) {
            if ((*t & 0xE0) == 0xC0) t_bytes = 2;
            else if ((*t & 0xF0) == 0xE0) t_bytes = 3;
            else if ((*t & 0xF8) == 0xF0) t_bytes = 4;
        }

        char *base = talloc_strndup(priv, t, t_bytes);

        // Extract pinyin for this character (space-separated)
        const char *p_end = p;
        while (*p_end && *p_end != ' ') p_end++;
        char *ruby = talloc_strndup(priv, p, p_end - p);

        char *ruby_tag = talloc_asprintf(priv, "{\\ruby{%s|%s}}", base, ruby);
        result = talloc_asprintf_append(result, "%s", ruby_tag);

        t += t_bytes;
        if (*p_end == ' ') p_end++;
        p = p_end;
    }

    return result;
}

static struct demux_packet *furigana_filter(struct sd_filter *ft,
                                            struct demux_packet *pkt)
{
    struct furigana_priv *priv = ft->priv;

    if (strcmp(ft->codec, "ass") != 0)
        return pkt;

    bstr text = sd_ass_pkt_text(ft, pkt, priv->offset);
    if (!text.start)
        return pkt;

    // Convert to plaintext for analysis
    char *plaintext = talloc_strndup(ft, text.start, text.len);
    bstr plain = sd_ass_to_plaintext(&plaintext, plaintext);
    if (!plain.start || !plain.len) {
        talloc_free(plaintext);
        return pkt;
    }

    // Run external text analysis
    char *analysis = run_text_analysis(priv, plain.start);
    talloc_free(plaintext);

    if (!analysis)
        return pkt;

    // Parse analysis output (format: original|reading per line or JSON)
    // For simplicity, assume analysis returns the reading for the whole text
    char *result_text = NULL;
    if (priv->use_furigana) {
        result_text = add_furigana_ass(priv, plain.start, analysis);
    } else if (priv->use_pinyin) {
        result_text = add_pinyin_ass(priv, plain.start, analysis);
    }

    talloc_free(analysis);

    if (!result_text)
        return pkt;

    // Create new packet with modified text
    // We need to reconstruct the ASS event with new text
    int offset = sd_ass_fmt_offset(ft->event_format);
    if (offset < 0)
        return pkt;

    // Find the text field start
    char *event = talloc_strdup(ft, pkt->buffer);
    char *field_start = event;
    for (int i = 0; i < offset; i++) {
        field_start = strchr(field_start, ',');
        if (!field_start) {
            talloc_free(event);
            return pkt;
        }
        field_start++;
    }

    // Find end of text field (next comma or end)
    char *field_end = strchr(field_start, ',');
    if (!field_end)
        field_end = event + strlen(event);

    // Replace text field
    size_t prefix_len = field_start - event;
    size_t suffix_len = strlen(field_end);
    char *new_event = talloc_size(ft, prefix_len + strlen(result_text) + suffix_len + 1);
    memcpy(new_event, event, prefix_len);
    memcpy(new_event + prefix_len, result_text, strlen(result_text));
    memcpy(new_event + prefix_len + strlen(result_text), field_end, suffix_len + 1);

    talloc_free(event);

    struct demux_packet *new_pkt = new_demux_packet_from(ft->packet_pool, new_event, strlen(new_event) + 1);
    talloc_free(new_event);

    if (new_pkt) {
        new_pkt->pts = pkt->pts;
        new_pkt->duration = pkt->duration;
        new_pkt->pos = pkt->pos;
    }

    return new_pkt;
}

static bool furigana_init(struct sd_filter *ft)
{
    struct mp_sub_filter_opts *opts = ft->opts;

    if (strcmp(ft->codec, "ass") != 0)
        return false;

    if (!opts->furigana_enable)
        return false;

    if (!(opts->furigana_command && opts->furigana_command[0]))
        return false;

    struct furigana_priv *p = talloc_zero(ft, struct furigana_priv);
    talloc_set_destructor(p, destruct_priv);
    p->log = ft->log;

    p->command = talloc_strdup(p, opts->furigana_command);
    if (opts->furigana_args) {
        int count = 0;
        while (opts->furigana_args[count]) count++;
        p->args = talloc_array(p, char *, count + 1);
        for (int i = 0; i < count; i++)
            p->args[i] = talloc_strdup(p, opts->furigana_args[i]);
        p->args[count] = NULL;
    }
    p->offset = sd_ass_fmt_offset(ft->event_format);
    p->use_furigana = opts->furigana_mode == 0;
    p->use_pinyin = opts->furigana_mode == 1;
    p->lang_hint = opts->furigana_lang ? talloc_strdup(p, opts->furigana_lang) : NULL;

    if (p->offset < 0) {
        mp_err(ft->log, "Invalid ASS format\n");
        return false;
    }

    ft->priv = p;
    return true;
}

static void furigana_uninit(struct sd_filter *ft)
{
    // destruct_priv handles cleanup
}

const struct sd_filter_functions sd_filter_furigana = {
    .init = furigana_init,
    .filter = furigana_filter,
    .uninit = furigana_uninit,
};