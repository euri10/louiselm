buildscript {
    dependencies {
        // AGP 9.5 defaults to KGP 2.2.10, which still calls Configuration.setVisible (KT-78754).
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:2.3.21")
    }
}

plugins {
    id("com.android.application") version "9.5.3" apply false
    id("com.google.gms.google-services") version "4.6.0" apply false
}

providers.gradleProperty("louiselmGateRun").orNull?.let { run ->
    require(run.matches(Regex("run\\.[A-Za-z0-9]{8}"))) { "louiselmGateRun must name a gradle-gate run" }
    val buildRoot = layout.projectDirectory.dir(".gate-runs/$run/build")
    allprojects {
        layout.buildDirectory.set(buildRoot.dir(name))
    }
}
