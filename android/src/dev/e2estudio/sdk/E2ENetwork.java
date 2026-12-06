package dev.e2estudio.sdk;

import org.json.*;
import java.io.IOException;
import java.lang.reflect.*;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.regex.Pattern;

/**
 * SDK 0.4: the OkHttp requests of a Debug build (Retrofit and React Native included) for E2E Studio, at {@code GET /network}.
 * The SDK's Gradle line makes every {@code okhttp3.OkHttpClient} add {@link #okhttp}'s interceptor in Debug builds; the
 * interceptor sends each request on unchanged and keeps a copy. OkHttp is reached by reflection, so the SDK has no dependency
 * on it and an app without OkHttp is not touched. Before Studio's session starts (its token arrives with the first activity,
 * after Application.onCreate) the first 50 calls of the first minute are kept, so start-up requests are not lost; a Debug run
 * without Studio keeps nothing after that. The launch argument {@code e2e.sdk.network=off} turns it off for one launch.
 * The interceptor also answers Studio's {@code mock()} and {@code blockRequest()} (capability {@code mock}): from the launch
 * ({@code e2e.sdk.mocks}) and as the test changes them ({@code POST /network/mocks}).
 */
public final class E2ENetwork {
    static final int KEPT = 300, BEFORE_SESSION = 50, PAGE = 50, TEXT_LIMIT = 20000;
    private static final long BORN = System.currentTimeMillis();
    private static final List<JSONObject> CALLS = new ArrayList<>();
    private static long seq;
    private static volatile boolean session, off, hooked;
    private static volatile Object interceptor;
    private static volatile List<Mock> mocks = Collections.emptyList();

    private E2ENetwork() {}

    /** One {@code mock()} or {@code blockRequest()}. Studio sends the URL pattern as a regular expression, so it means what it means in web tests. */
    static final class Mock {
        final String url, method, body, contentType, set; final Pattern regex; final int status; final boolean abort, fallback;
        Mock(JSONObject o) throws JSONException {
            url = o.getString("url"); regex = Pattern.compile(o.getString("regex"));
            method = o.isNull("method") ? null : o.getString("method"); status = o.optInt("status", 200);
            body = o.optString("body", ""); contentType = o.optString("contentType", "text/plain");
            abort = o.optBoolean("abort"); fallback = o.optBoolean("fallback"); set = o.isNull("set") ? null : o.optString("set", null);
        }
        boolean matches(String m, String u) { return (method == null || method.equalsIgnoreCase(m)) && regex.matcher(u).matches(); }
    }
    /** The test's whole list; an entry that cannot be read is left out. */
    static void setMocks(JSONArray list) {
        List<Mock> parsed = new ArrayList<>();
        for (int i = 0; list != null && i < list.length(); i++) try { parsed.add(new Mock(list.getJSONObject(i))); } catch (Exception ignored) {}
        mocks = Collections.unmodifiableList(parsed);
    }
    /** The newest mock for this request, as in the browser and Studio's proxy. */
    static Mock mock(String method, String url) {
        List<Mock> all = mocks;
        for (int i = all.size() - 1; i >= 0; i--) if (all.get(i).matches(method, url)) return all.get(i);
        return null;
    }
    /** A server that answers these is down, not saying no; 500 stays the server's answer. */
    static boolean serverFailed(int status) { return status == 502 || status == 503 || status == 504; }

    /** Called from OkHttpClient's constructor (Debug builds through the SDK's Gradle line); adds the interceptor once. */
    public static void okhttp(Object builder) {
        try {
            Object mine = interceptor(builder.getClass().getClassLoader());
            @SuppressWarnings("unchecked") List<Object> list = (List<Object>) builder.getClass().getMethod("interceptors").invoke(builder);
            for (Object each : list) if (each == mine) return; // newBuilder() copies it
            // First, so it sees what the app sent and what came back, also when an app interceptor answers by itself.
            list.add(0, mine);
            hooked = true;
        } catch (Throwable ignored) { /* An OkHttp this SDK does not know is left as it is. */ }
    }

    /** The session started: what the app sent from now on is kept, unless this launch turned it off. */
    static void sessionStarted(boolean disabled, String launchMocks) {
        off = disabled;
        session = !disabled;
        if (disabled) synchronized (CALLS) { CALLS.clear(); }
        // Mocks set before launchApp() answer the app's requests from its first screen on.
        else if (launchMocks != null) try {
            setMocks(new JSONArray(new String(android.util.Base64.decode(launchMocks, android.util.Base64.DEFAULT), "UTF-8")));
        } catch (Exception ignored) { /* An unreadable list leaves the app unmocked; the test's mock() is sent again after launch. */ }
    }
    static boolean observing() { return !off; }
    static boolean hooked() { return hooked; }

    private static boolean keeping() {
        return session || (!off && System.currentTimeMillis() - BORN < 60_000);
    }

    static void record(JSONObject call) {
        synchronized (CALLS) {
            if (!session && CALLS.size() >= BEFORE_SESSION) return;
            try { call.put("seq", ++seq); } catch (JSONException ignored) {}
            CALLS.add(call);
            while (CALLS.size() > KEPT) CALLS.remove(0);
        }
    }

    /** The calls after {@code after}, oldest first; {@code now} is this phone's clock, which Studio moves them by. */
    static JSONObject page(long after) throws JSONException {
        synchronized (CALLS) {
            JSONArray calls = new JSONArray();
            int newer = 0;
            long next = Math.min(after, seq);
            for (JSONObject call : CALLS) {
                long n = call.optLong("seq");
                if (n <= after) continue;
                newer++;
                if (calls.length() < PAGE) { calls.put(call); next = n; }
            }
            return new JSONObject().put("now", System.currentTimeMillis()).put("next", next).put("more", newer > calls.length()).put("calls", calls);
        }
    }

    private static Object interceptor(ClassLoader loader) throws ClassNotFoundException {
        Object existing = interceptor;
        if (existing != null) return existing;
        synchronized (E2ENetwork.class) {
            if (interceptor == null) {
                Class<?> type = Class.forName("okhttp3.Interceptor", false, loader);
                interceptor = Proxy.newProxyInstance(loader, new Class<?>[]{type}, new InvocationHandler() {
                    public Object invoke(Object proxy, Method method, Object[] args) throws Throwable {
                        if (method.getDeclaringClass() == Object.class) {
                            if (method.getName().equals("equals")) return proxy == args[0];
                            if (method.getName().equals("hashCode")) return System.identityHashCode(proxy);
                            return "E2E Studio SDK network interceptor";
                        }
                        return intercept(args[0]);
                    }
                });
            }
            return interceptor;
        }
    }

    private static Object call(Object target, String name, Object... args) throws Throwable {
        for (Method m : target.getClass().getMethods())
            if (m.getName().equals(name) && m.getParameterTypes().length == args.length) {
                try { return m.invoke(target, args); }
                catch (InvocationTargetException e) { throw e.getCause(); }
            }
        throw new NoSuchMethodException(name);
    }

    private static Object intercept(Object chain) throws Throwable {
        Object request = call(chain, "request");
        if (!keeping()) return call(chain, "proceed", request);
        long started = System.currentTimeMillis(), nanos = System.nanoTime();
        JSONObject entry = new JSONObject();
        String method = String.valueOf(call(request, "method")), url = String.valueOf(call(request, "url"));
        Mock mock = mock(method, url);
        try {
            entry.put("method", method).put("url", url)
                .put("authorized", call(request, "header", "Authorization") != null).put("startedAtMs", started);
            String body = requestBody(call(request, "body"));
            if (body != null) entry.put("body", body);
        } catch (Throwable ignored) { /* The request goes out whatever could be read of it. */ }
        if (mock != null && !mock.fallback) return answer(request, mock, entry, nanos);
        Object response;
        try { response = call(chain, "proceed", request); }
        catch (Throwable e) {
            // fallback = true: no connection or no answer in time (OkHttp's own timeouts) and the mock answers instead.
            if (mock != null && e instanceof IOException) return answer(request, mock, entry, nanos);
            finish(entry, nanos, null, null, null, e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
            throw e;
        }
        if (mock != null && serverFailed((Integer) call(response, "code"))) {
            try { call(response, "close"); } catch (Throwable ignored) {}
            return answer(request, mock, entry, nanos);
        }
        try {
            String type = (String) call(response, "header", "Content-Type");
            if (type == null) { // A response an app interceptor built itself may carry its type only on the body.
                Object body = call(response, "body");
                Object media = body == null ? null : call(body, "contentType");
                if (media != null) type = media.toString();
            }
            if (!media(type)) {
                String text = null;
                // peekBody waits for its bytes, so a stream that stays open (server-sent events, NDJSON) is never peeked.
                if (text(type) && !streaming(type)) text = (String) call(call(response, "peekBody", (long) (TEXT_LIMIT * 4)), "string");
                finish(entry, nanos, (Integer) call(response, "code"), type, text, null);
            }
        } catch (Throwable ignored) { /* The app gets its response even if this one could not be read. */ }
        return response;
    }

    /** The mock's answer as an OkHttp response (status, type, body), or a failed connection for blockRequest() / abort = true. */
    @SuppressWarnings({"unchecked", "rawtypes"})
    private static Object answer(Object request, Mock mock, JSONObject entry, long nanos) throws Throwable {
        try { entry.put("mockedBy", mock.url); if (mock.set != null) entry.put("mockSet", mock.set); } catch (JSONException ignored) {}
        if (mock.abort) {
            finish(entry, nanos, null, null, null, "Blocked by the test");
            throw new IOException("Blocked by E2E Studio: " + mock.url);
        }
        ClassLoader loader = request.getClass().getClassLoader();
        Class<?> mediaType = Class.forName("okhttp3.MediaType", true, loader);
        Object type = mediaType.getMethod("parse", String.class).invoke(null, mock.contentType);
        Object body = Class.forName("okhttp3.ResponseBody", true, loader).getMethod("create", mediaType, String.class).invoke(null, type, mock.body);
        Object builder = Class.forName("okhttp3.Response$Builder", true, loader).getConstructor().newInstance();
        call(builder, "request", request);
        call(builder, "protocol", Enum.valueOf((Class) Class.forName("okhttp3.Protocol", true, loader), "HTTP_1_1"));
        call(builder, "code", mock.status);
        call(builder, "message", "Mocked by E2E Studio");
        call(builder, "header", "Content-Type", mock.contentType);
        call(builder, "body", body);
        Object response = call(builder, "build");
        finish(entry, nanos, mock.status, mock.contentType, mock.body, null);
        return response;
    }

    /** Small text bodies only: a streamed, one-shot or duplex body must be written once, by OkHttp. */
    private static String requestBody(Object body) throws Throwable {
        if (body == null) return null;
        Object type = call(body, "contentType");
        long length = (Long) call(body, "contentLength");
        if (length <= 0 || length > TEXT_LIMIT * 4 || (type != null && !text(String.valueOf(type)))) return null;
        for (String flag : new String[]{"isOneShot", "isDuplex"}) {
            try { if (Boolean.TRUE.equals(call(body, flag))) return null; } catch (NoSuchMethodException older) { /* OkHttp before 3.14 */ }
        }
        Object buffer = Class.forName("okio.Buffer", true, body.getClass().getClassLoader()).getConstructor().newInstance();
        call(body, "writeTo", buffer);
        return cut((String) call(buffer, "readUtf8"));
    }

    private static void finish(JSONObject entry, long nanos, Integer status, String type, String text, String failure) {
        try {
            entry.put("durationMs", (System.nanoTime() - nanos) / 1_000_000);
            if (status != null) entry.put("status", status.intValue());
            if (type != null) entry.put("contentType", type);
            if (text != null && !text.isEmpty()) entry.put("responseBody", cut(text));
            if (failure != null) entry.put("failure", failure);
            if (entry.has("url")) record(entry);
        } catch (JSONException ignored) {}
    }

    private static String cut(String text) { return text.length() > TEXT_LIMIT ? text.substring(0, TEXT_LIMIT) : text; }
    /** Images, video, audio and fonts are left out, as the web recorder keeps only XHR and fetch. */
    static boolean media(String type) {
        if (type == null) return false;
        String t = type.toLowerCase(java.util.Locale.ROOT);
        return t.startsWith("image/") || t.startsWith("video/") || t.startsWith("audio/") || t.startsWith("font/");
    }
    static boolean streaming(String type) {
        String t = type.toLowerCase(java.util.Locale.ROOT);
        return t.contains("event-stream") || t.contains("ndjson") || t.contains("stream+json") || t.contains("grpc");
    }
    static boolean text(String type) {
        if (type == null) return false;
        String t = type.toLowerCase(java.util.Locale.ROOT);
        return t.startsWith("text/") || t.contains("json") || t.contains("xml") || t.contains("javascript") || t.contains("x-www-form-urlencoded") || t.contains("graphql");
    }
}
