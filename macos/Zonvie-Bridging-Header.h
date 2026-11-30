#include "../include/zonvie_core.h"
#include "../include/zonvie_frontend.h"
#include "../include/zonvie_hbft.h"

// The runtime's autorelease pool entry points, for callbacks the core makes
// on its own thread: a pool that must open and close in one statement each,
// where wrapping a long callback body in autoreleasepool {} is not practical.
void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *pool);
