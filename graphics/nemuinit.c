/* Minimal Android Binder endpoint for the host callbacks used during guest boot.
 * The software display has no Windows host to dispatch commands to.
 */
#include <stdint.h>

typedef struct AIBinder AIBinder;
typedef struct AIBinder_Class AIBinder_Class;
typedef struct AParcel AParcel;
typedef struct AStatus AStatus;
extern AIBinder_Class *AIBinder_Class_define(const char *, void *(*)(void *),
    void (*)(void *), int (*)(AIBinder *, uint32_t, const AParcel *, AParcel *));
extern AIBinder *AIBinder_new(const AIBinder_Class *, void *);
extern void AIBinder_decStrong(AIBinder *);
extern int AParcel_readStrongBinder(const AParcel *, AIBinder **);
extern AStatus *AStatus_newOk(void);
extern AStatus *AStatus_fromExceptionCode(int);
extern int AParcel_writeStatusHeader(AParcel *, const AStatus *);
extern void AStatus_delete(AStatus *);
extern int AServiceManager_addService(AIBinder *, const char *);
extern void ABinderProcess_joinThreadPool(void);
extern void _exit(int);

static AIBinder *callbacks[2];
static void *create(void *object) { return object; }
static void destroy(void *object) { (void)object; }

static int transact(AIBinder *self, uint32_t code, const AParcel *in, AParcel *out) {
    (void)self;
    AStatus *status;
    /* INemuInit 2 and 3 register the IME and management callbacks. */
    if (code == 2 || code == 3) {
        AIBinder *next = 0;
        int result = AParcel_readStrongBinder(in, &next);
        if (result) return result;
        AIBinder **slot = &callbacks[code - 2];
        if (*slot) AIBinder_decStrong(*slot);
        *slot = next;
        status = AStatus_newOk();
    } else if (code == 1 || code == 8) {
        /* Host notifications have no desktop subscriber or replay queue. */
        status = AStatus_newOk();
    } else {
        status = AStatus_fromExceptionCode(-7); /* EX_UNSUPPORTED_OPERATION */
    }
    int result = AParcel_writeStatusHeader(out, status);
    AStatus_delete(status);
    return result;
}

void run_service(void) {
    AIBinder_Class *type = AIBinder_Class_define("android.INemuInit", create, destroy, transact);
    AIBinder *binder = AIBinder_new(type, 0);
    if (AServiceManager_addService(binder, "nemuinit")) _exit(1);
    ABinderProcess_joinThreadPool();
    _exit(1);
}

/* Minimal x86_64 process entry, linked against the guest's bionic libraries. */
__asm__(".global _start\n_start:\n andq $-16, %rsp\n call run_service\n ud2");
