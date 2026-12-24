allprojects {
    repositories {
        google()
        mavenCentral()
    }
}
val sharedBuild = rootProject.layout.projectDirectory.dir("../build")
rootProject.layout.buildDirectory.set(sharedBuild)
subprojects {
    project.layout.buildDirectory.set(sharedBuild.dir(project.name))
}
subprojects {
    project.evaluationDependsOn(":app")
}
tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
