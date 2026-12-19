#ifndef BLUR_SERVER_H
#define BLUR_SERVER_H
#ifdef __APPLE__
#include <zlib.h>
#endif
#include <stdint.h>
#include <stdbool.h>

typedef struct BlurServer BlurServer;
typedef void (*BlurFailure)(uint16_t port, int status);
BlurServer *blur_start(const char *root, uint16_t port, const char *token, BlurFailure failure);
BlurServer *blur_start_online(const char *root, uint16_t port, const char *token, const char *origin, BlurFailure failure);
BlurServer *blur_start_overlay(const char *root, const char *overlay, uint16_t port, const char *token, const char *origin, BlurFailure failure);
uint16_t blur_port(const BlurServer *server);
bool blur_ready(BlurServer *server);
void blur_stop(BlurServer *server);
bool blur_valid_html(const char *root, const char *relative);
#endif
