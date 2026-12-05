package com.selfmusic.backend.meta;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.info.BuildProperties;
import org.springframework.stereotype.Component;

/**
 * 服务端构建信息：版本 / commit / 构建时间 / API 级别。
 *
 * <p>版本解析优先级：{@code APP_VERSION} 环境变量 → Spring Boot build-info →
 * jar 清单 {@code Implementation-Version} → {@code dev}。开发态
 * （{@code spring-boot:run} / IDE）没有 build-info 与 jar 清单，回退
 * {@code dev}。</p>
 */
@Component
public class ServerBuildInfo {

    /** 客户端可据此判断服务端 API 能力；随不兼容变更递增。 */
    public static final int API_LEVEL = 1;

    private final String version;
    private final String commit;
    private final String builtAt;

    @Autowired
    public ServerBuildInfo(ObjectProvider<BuildProperties> buildProperties) {
        BuildProperties build = buildProperties.getIfAvailable();
        this.version = firstNonBlank(
                System.getenv("APP_VERSION"),
                build != null ? build.getVersion() : null,
                ServerBuildInfo.class.getPackage().getImplementationVersion(),
                "dev");
        this.commit = firstNonBlank(System.getenv("APP_COMMIT"), "");
        this.builtAt = firstNonBlank(
                System.getenv("APP_BUILD_TIME"),
                build != null && build.getTime() != null ? build.getTime().toString() : null,
                "");
    }

    /** 包级可见：仅用于单元测试注入固定值。 */
    ServerBuildInfo(String version, String commit, String builtAt) {
        this.version = version;
        this.commit = commit;
        this.builtAt = builtAt;
    }

    public String version() {
        return version;
    }

    public String commit() {
        return commit;
    }

    public String builtAt() {
        return builtAt;
    }

    public int apiLevel() {
        return API_LEVEL;
    }

    private static String firstNonBlank(String... values) {
        for (String value : values) {
            if (value != null && !value.isBlank()) {
                return value.trim();
            }
        }
        return "";
    }
}
