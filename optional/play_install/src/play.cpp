#define DLIB_LOG_DOMAIN "ShardPilotPlay"
#include <dmsdk/extension/extension.h>

#if defined(ANDROID)
#include <dmsdk/dlib/android.h>

static const char* TYPE = "ShardPilotPlay.connection";

struct Connection {
    jobject instance;
    jmethodID poll;
    jmethodID close;
    jfieldID query;
    jfieldID click;
    jfieldID install;
};

static bool Failed(JNIEnv* env) {
    if (!env->ExceptionCheck()) return false;
    env->ExceptionClear();
    return true;
}

static void Release(JNIEnv* env, Connection* c) {
    if (!c->instance) return;
    env->CallVoidMethod(c->instance, c->close);
    Failed(env);
    env->DeleteGlobalRef(c->instance);
    c->instance = 0;
}

static bool Connect(JNIEnv* env, jobject activity, Connection* c) {
    jclass type = dmAndroid::LoadClass(env, "com.shardpilot.defold.PlayReferrer");
    if (Failed(env) || !type) return false;
    jmethodID ctor = env->GetMethodID(type, "<init>", "()V");
    if (Failed(env) || !ctor) return false;
    jmethodID start = env->GetMethodID(type, "start", "(Landroid/content/Context;)V");
    if (Failed(env) || !start) return false;
    c->poll = env->GetMethodID(type, "poll", "()I");
    if (Failed(env) || !c->poll) return false;
    c->close = env->GetMethodID(type, "close", "()V");
    if (Failed(env) || !c->close) return false;
    c->query = env->GetFieldID(type, "query", "[B");
    if (Failed(env) || !c->query) return false;
    c->click = env->GetFieldID(type, "click", "J");
    if (Failed(env) || !c->click) return false;
    c->install = env->GetFieldID(type, "install", "J");
    if (Failed(env) || !c->install) return false;
    jobject local = env->NewObject(type, ctor);
    if (Failed(env) || !local) return false;
    c->instance = env->NewGlobalRef(local);
    if (Failed(env) || !c->instance) return false;
    env->CallVoidMethod(c->instance, start, activity);
    if (!Failed(env)) return true;
    Release(env, c);
    return false;
}

static int OpenDemo(lua_State* L) {
    const char* url = luaL_checkstring(L, 1);
    dmAndroid::ThreadAttacher thread;
    JNIEnv* env = thread.GetEnv();
    if (!env || !thread.GetActivity()) return 0;
    if (env->PushLocalFrame(8) < 0) { Failed(env); return 0; }
    jclass type = dmAndroid::LoadClass(env, "com.shardpilot.defold.ShardPilotDemo");
    jmethodID open = Failed(env) || !type ? 0 :
        env->GetStaticMethodID(type, "open", "(Landroid/app/Activity;Ljava/lang/String;)Z");
    jstring address = Failed(env) || !open ? 0 : env->NewStringUTF(url);
    bool ok = !Failed(env) && address &&
        env->CallStaticBooleanMethod(type, open, thread.GetActivity()->clazz, address);
    if (Failed(env)) ok = false;
    env->PopLocalFrame(0);
    lua_pushboolean(L, ok);
    return 1;
}

static int Start(lua_State* L) {
    Connection* c = (Connection*)lua_newuserdata(L, sizeof(Connection));
    c->instance = 0;
    luaL_getmetatable(L, TYPE);
    lua_setmetatable(L, -2);
    dmAndroid::ThreadAttacher thread;
    JNIEnv* env = thread.GetEnv();
    if (!env || !thread.GetActivity()) return 0;
    if (env->PushLocalFrame(16) < 0) {
        Failed(env);
        return 0;
    }
    bool ok = Connect(env, thread.GetActivity()->clazz, c);
    env->PopLocalFrame(0);
    return ok ? 1 : 0;
}

static int Poll(lua_State* L) {
    Connection* c = (Connection*)luaL_checkudata(L, 1, TYPE);
    dmAndroid::ThreadAttacher thread;
    JNIEnv* env = thread.GetEnv();
    if (!env || !c->instance) {
        lua_pushliteral(L, "unavailable");
        return 1;
    }
    jint state = env->CallIntMethod(c->instance, c->poll);
    if (Failed(env) || state < 0 || state > 5) state = 4;
    static const char* states[] = {"pending", "ok", "unsupported", "unavailable", "failed", "malformed"};
    if (state != 1 && state != 5) {
        lua_pushstring(L, states[state]);
        return 1;
    }
    jbyte bytes[8192];
    jsize size = 0;
    jbyteArray query = (jbyteArray)env->GetObjectField(c->instance, c->query);
    if (Failed(env)) state = 4;
    if (query) {
        size = env->GetArrayLength(query);
        if (size > 0 && size <= (jsize)sizeof(bytes)) env->GetByteArrayRegion(query, 0, size, bytes);
        env->DeleteLocalRef(query);
        if (Failed(env) || size > (jsize)sizeof(bytes)) state = 4;
    } else if (state == 1) state = 4;
    jlong click = env->GetLongField(c->instance, c->click);
    if (Failed(env)) state = 4;
    jlong install = env->GetLongField(c->instance, c->install);
    if (Failed(env)) state = 4;
    lua_pushstring(L, states[state]);
    if (state == 4) return 1;
    lua_pushlstring(L, (const char*)bytes, size);
    lua_pushnumber(L, (lua_Number)click);
    lua_pushnumber(L, (lua_Number)install);
    return 4;
}

static int Close(lua_State* L) {
    Connection* c = (Connection*)luaL_checkudata(L, 1, TYPE);
    if (c->instance) {
        dmAndroid::ThreadAttacher thread;
        if (thread.GetEnv()) Release(thread.GetEnv(), c);
    }
    return 0;
}

static ExtensionResult InitializePlay(ExtensionParams* params) {
    lua_State* L = params->m_L;
    luaL_newmetatable(L, TYPE);
    lua_pushcfunction(L, Close);
    lua_setfield(L, -2, "__gc");
    lua_pop(L, 1);
    static const luaL_Reg functions[] = {{"start", Start}, {"poll", Poll}, {"close", Close}, {0, 0}};
    static const luaL_Reg demos[] = {{"open", OpenDemo}, {0, 0}};
    luaL_register(L, "shardpilot_demo", demos);
    lua_pop(L, 1);
    luaL_register(L, "shardpilot_play_referrer", functions);
    lua_pop(L, 1);
    return EXTENSION_RESULT_OK;
}
#endif

#if defined(DM_PLATFORM_IOS)
extern ExtensionResult InitializeDemo(ExtensionParams*);
static ExtensionResult InitializePlay(ExtensionParams* params) { return InitializeDemo(params); }
#endif

#if defined(DM_DECLARE_EXTENSION_3)
static ExtensionResult RegisterPlay(HExtension handle) {
#if defined(ANDROID) || defined(DM_PLATFORM_IOS)
    ExtensionSetInitializeFn(handle, InitializePlay);
#else
    (void)handle;
#endif
    return EXTENSION_RESULT_OK;
}

DM_DECLARE_EXTENSION(ShardPilotPlay, RegisterPlay, 0);
#else
// Defold before 1.14.2 has only the declaration with every callback in it.
#if !defined(ANDROID) && !defined(DM_PLATFORM_IOS)
static ExtensionResult InitializePlay(ExtensionParams*) {
    return EXTENSION_RESULT_OK;
}
#endif

DM_DECLARE_EXTENSION(ShardPilotPlay, "ShardPilotPlay", 0, 0, InitializePlay, 0, 0, 0);
#endif
