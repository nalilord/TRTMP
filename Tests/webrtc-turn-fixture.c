// Run only inside the private network namespace created by webrtc-turn-smoke.sh.
#include <juice/juice.h>
#include <stdlib.h>
#include <unistd.h>

int main(void) {
    const char *password = getenv("TRTMP_TEST_TURN_PASSWORD");
    if (!password || !*password) return 1;
    juice_server_credentials_t credentials = {"probe", password, 8};
    juice_server_config_t config = {
        .credentials = &credentials, .credentials_count = 1,
        .bind_address = "192.0.2.2", .external_address = "192.0.2.2",
        .port = 3478, .realm = "probe.test"
    };
    juice_server_t *server = juice_server_create(&config);
    if (!server) return 1;
    sleep(60);
    juice_server_destroy(server);
    return 0;
}
