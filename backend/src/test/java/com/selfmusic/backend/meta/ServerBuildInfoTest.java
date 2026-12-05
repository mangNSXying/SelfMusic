package com.selfmusic.backend.meta;

import org.junit.jupiter.api.Test;
import org.springframework.context.annotation.AnnotationConfigApplicationContext;

import static org.junit.jupiter.api.Assertions.*;

/**
 * 回归：ServerBuildInfo 有测试用构造器，Spring 必须明确选 @Autowired 构造器，
 * 否则启动时报 "No default constructor found"（多个构造器 + 无注解）。
 */
class ServerBuildInfoTest {

    @Test
    void springCanInstantiateWithMultipleConstructors() {
        try (AnnotationConfigApplicationContext context =
                     new AnnotationConfigApplicationContext(ServerBuildInfo.class)) {
            ServerBuildInfo info = context.getBean(ServerBuildInfo.class);
            assertNotNull(info);
            assertEquals(ServerBuildInfo.API_LEVEL, info.apiLevel());
            assertNotNull(info.version());
            assertNotNull(info.commit());
            assertNotNull(info.builtAt());
        }
    }
}
