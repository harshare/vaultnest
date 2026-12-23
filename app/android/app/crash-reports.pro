# Crash reports (Crashes.kt) need line numbers. R8 still renames classes and
# files; the mapping.txt of the same build turns them back.
-keepattributes LineNumberTable,SourceFile
-renamesourcefileattribute SourceFile
