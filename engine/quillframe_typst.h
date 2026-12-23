#ifndef QUILLFRAME_TYPST_H
#define QUILLFRAME_TYPST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The caller owns returned engine/result handles. Calls using the same engine
 * must be serialized. Results do not borrow from an engine or other results. */
void *qf_engine_new(void);
void qf_engine_free(void *engine);
const char *qf_engine_version(void);

/* request_json is a NUL-terminated UTF-8 object; see README.md for its schema.
 * Compile errors are returned as a result with diagnostics and no PDF. */
void *qf_engine_compile(void *engine, const char *request_json);

/* Completes current UTF-8 buffers without changing the preview or allowing
 * package downloads. Offsets and ranges are zero-based UTF-8 bytes. The result
 * has no PDF; malformed requests and unavailable suggestions yield items: []. */
void *qf_engine_complete(void *engine, const char *request_json);

/* Jump results have no PDF. JSON is null when the current preview has no match.
 * Lines, UTF-8 byte columns and pages are one-based. x/y measure top-left points. */
void *qf_engine_jump_from_source(void *engine, const char *path, uint32_t line, uint32_t column);
void *qf_engine_jump_from_preview(void *engine, uint32_t page, double x, double y);

/* Strings and bytes are read-only and live until qf_result_free. Absent PDF
 * bytes yield NULL and (if length is not NULL) zero. Never free them directly. */
const char *qf_result_json(const void *result);
const uint8_t *qf_result_pdf(const void *result, size_t *length);
void qf_result_free(void *result);

#ifdef __cplusplus
}
#endif

#endif
