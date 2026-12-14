#ifndef BLUR_SERVER_H
#define BLUR_SERVER_H
#include <stdint.h>
#include <stdbool.h>

typedef struct BlurServer BlurServer;
typedef void (*BlurFailure)(uint16_t port, int status, const char *relative_path, bool report_to_launcher);
BlurServer *blur_start(const char *root, uint16_t port, const char *token, BlurFailure failure);
uint16_t blur_port(const BlurServer *server);
bool blur_ready(BlurServer *server);
void blur_stop(BlurServer *server);
bool blur_valid_html(const char *root, const char *relative);
#endif
