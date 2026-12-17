#!/bin/bash

#===============================================================================
# Overview
#===============================================================================

# This script:
#  * Generates test suites using Randoop.
#  * Computes mutation score (mutants are generated using Major via ant).
#  * Computes code coverage (using Jacoco).
#
# Directories and files:
# - `build/randoop-tests*`: Randoop-created test suites.
# - `build/bin`: Compiled tests and code.
# - `results/$RESULTS_CSV`: CSV file containing summary statistics for each iteration (see -o flag)
# - `results/`: everything else specific to the most recent iteration.

#------------------------------------------------------------------------------
# Example usage:
#------------------------------------------------------------------------------
#   ./mutation-randoop.sh -c 1 -o info.csv commons-lang3-3.0

#------------------------------------------------------------------------------
# Options (command-line arguments):
#------------------------------------------------------------------------------
USAGE_STRING="usage: mutation-randoop.sh [-f features] [-o RESULTS_CSV] [-t total_time] [-c time_per_class] [-n num_iterations] [-s] [-r] [-v] [-h] TEST-CASE-NAME
  -f    Specify the Randoop features to use.
        Available features: BASELINE, BLOODHOUND, ORIENTEERING, DETECTIVE, GRT_FUZZING, ELEPHANT_BRAIN, CONSTANT_MINING.
        example usage: -f BASELINE,BLOODHOUND
  -o N  Write experiment results to this CSV file (N should end in '.csv').
        If the file does not exist, a header row will be created automatically.
        Paths are not allowed; only a filename may be given.
  -t N  Total time limit for test generation (in seconds).
  -c N  Per-class time limit (in seconds, default: 2s/class).
        Mutually exclusive with -t.
  -n N  Number of iterations to run the experiment (default: 1).
  -s    Skip mutation analysis (only run test generation and coverage).
  -r    Redirect logs and diagnostics to results/result/mutation_output.txt.
  -v    Enables verbose mode.
  -h    Displays this help message.
  TEST-CASE-NAME is the name of a jar file in ../subject-programs/, without .jar.
  Example: commons-lang3-3.0"

#------------------------------------------------------------------------------
# Prerequisites:
#------------------------------------------------------------------------------
# See file `prerequisites.md`.

# Fail this script on errors.
set -e
set -o pipefail

#===============================================================================
# Environment Setup
#===============================================================================

Generator=Randoop
generator=randoop
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
SCRIPT_NAME=$(basename -- "$0")
MAJOR_HOME=$(realpath "${SCRIPT_DIR}/build/major/")                                                # Major home directory, for mutation testing
RANDOOP_JAR=$(realpath "${SCRIPT_DIR}/build/randoop-all-4.3.4.jar")                                # Randoop jar file
JACOCO_AGENT_JAR=$(realpath "${SCRIPT_DIR}/build/jacocoagent.jar")                                 # For Bloodhound
JACOCO_CLI_JAR=$(realpath "${SCRIPT_DIR}/build/jacococli.jar")                                     # For coverage report generation
REPLACECALL_JAR=$(realpath "${SCRIPT_DIR}/build/replacecall-4.3.4.jar")                            # For replacing undesired method calls
CHECKER_QUAL_JAR=$(realpath "${SCRIPT_DIR}/build/checker-framework/checker/dist/checker-qual.jar") # For Randoop Impurity

. "$SCRIPT_DIR/defs.sh" # Define shell functions.

require_directory "$MAJOR_HOME"
require_file "$RANDOOP_JAR"
require_file "$JACOCO_AGENT_JAR"
require_file "$JACOCO_CLI_JAR"
require_file "$REPLACECALL_JAR"
require_file "$CHECKER_QUAL_JAR"

\usejdk8
JAVA_VER=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | awk -F '.' '{sub("^$", "0", $2); print ($1=="1")?$2:$1}')
if [[ "$JAVA_VER" -ne 8 ]]; then
  echo "Error: Java 8 is required. Set JAVA8_HOME to a JDK 8 installation." >&2
  exit 2
fi

#===============================================================================
# Argument Parsing & Experiment Configuration
#===============================================================================

if [ $# -eq 0 ]; then
  echo "${SCRIPT_NAME}: $USAGE_STRING"
  exit 2
fi

NUM_LOOP=1      # Number of experiment runs (10 in GRT paper)
VERBOSE=0       # Verbose option
REDIRECT=0      # Redirect output to mutation_output.txt
SKIP_MUTATION=0 # Skip mutation analysis
UUID=$(uuidgen) # Generate a unique identifier per instance

# Parse command-line arguments
while getopts ":hvrsf:o:t:c:n:" opt; do
  case ${opt} in
    h)
      # Display help message
      echo "$USAGE_STRING"
      exit 0
      ;;
    v)
      # Verbose mode
      VERBOSE=1
      ;;
    r)
      # Redirect output to a log file
      REDIRECT=1
      ;;
    s)
      # Skip mutation analysis
      SKIP_MUTATION=1
      ;;
    f)
      FEATURES_OPT="$OPTARG"
      ;;
    o)
      RESULTS_CSV="$OPTARG"
      ;;
    t)
      # Total experiment time, mutually exclusive with SECONDS_PER_CLASS
      TOTAL_TIME="$OPTARG"
      ;;
    c)
      # Default seconds per class.
      # The paper runs Randoop/EvoSuite with 4 different time limits:
      # 2 s/class, 10 s/class, 30 s/class, and 60 s/class.
      SECONDS_PER_CLASS="$OPTARG"
      ;;
    n)
      # Number of iterations to run the experiment
      NUM_LOOP="$OPTARG"
      ;;
    \?)
      echo "${SCRIPT_NAME}: invalid option: -$OPTARG" >&2
      echo "$USAGE_STRING"
      exit 2
      ;;
    :)
      echo "${SCRIPT_NAME}: option -$OPTARG requires an argument." >&2
      echo "$USAGE_STRING"
      exit 2
      ;;
  esac
done

shift $((OPTIND - 1))

if [[ -z "$RESULTS_CSV" ]]; then
  echo "${SCRIPT_NAME}: No -o command-line argument given."
  exit 2
fi
require_csv_basename "$RESULTS_CSV"

if [[ -n "$FEATURES_OPT" ]]; then
  IFS=',' read -r -a RANDOOP_FEATURES <<< "$FEATURES_OPT"
else
  RANDOOP_FEATURES=("BASELINE")
fi

declare -A FEATURE_FLAGS
FEATURE_FLAGS=(
  ["BLOODHOUND"]="--method-selection=BLOODHOUND"
  ["ORIENTEERING"]="--input-selection=ORIENTEERING"
  ["DETECTIVE"]="--call-non-sut-methods=true"
  ["GRT_FUZZING"]="--grt-fuzzing=true"
  ["ELEPHANT_BRAIN"]="--cast-to-run-time-type=true"
  ["CONSTANT_MINING"]="--literal-tfidf=true --literal-tfidf-probability=0.3 --include-superclass-literals=true"
  ["BASELINE"]=""
)

# Convert feature names to Randoop command-line options.
EXPANDED_FEATURE_FLAGS=()
for feat in "${RANDOOP_FEATURES[@]}"; do
  if [[ "${FEATURE_FLAGS[$feat]+exists}" ]]; then
    flag="${FEATURE_FLAGS[$feat]}"
    if [[ -n "$flag" ]]; then
      # Split multi-argument feature strings into separate array entries
      # shellcheck disable=SC2206
      split_flags=($flag)
      EXPANDED_FEATURE_FLAGS+=("${split_flags[@]}")
    fi
  else
    echo "${SCRIPT_NAME}: error: unknown feature '$feat'"
    echo "Valid features are: ${!FEATURE_FLAGS[*]}"
    exit 2
  fi
done

# Enforce that mutually exclusive options are not bundled together
if [[ -n "$TOTAL_TIME" ]] && [[ -n "$SECONDS_PER_CLASS" ]]; then
  echo "${SCRIPT_NAME}: Options -t and -c cannot be used together in any form (e.g., -t -c)."
  exit 2
fi

# Default to 2 seconds per class if not specified
if [[ -z "$SECONDS_PER_CLASS" ]] && [[ -z "$TOTAL_TIME" ]]; then
  SECONDS_PER_CLASS=2
fi

# Name of the subject program.
SUBJECT_PROGRAM="$1"

if [[ -z "$SUBJECT_PROGRAM" ]]; then
  echo "${SCRIPT_NAME}: error: SUBJECT-PROGRAM is required." >&2
  echo "$USAGE_STRING"
  exit 2
fi

# Select the ant executable based on the subject program
if [ "$SUBJECT_PROGRAM" == "bcel-5.2" ] || [ "$SUBJECT_PROGRAM" = "ClassViewer-5.0.5b" ] || [ "$SUBJECT_PROGRAM" = "jcommander-1.35" ] || [ "$SUBJECT_PROGRAM" = "fixsuite-r48" ]; then
  ANT="ant-replacecall"
  chmod +x "$MAJOR_HOME"/bin/ant-replacecall
else
  ANT="ant"
fi

echo "Running mutation test on $SUBJECT_PROGRAM"
echo

#===============================================================================
# Program Paths & Dependencies
#===============================================================================

# Path to the base directory of the source code.
SRC_BASE_DIR="$(realpath "$SCRIPT_DIR/../subject-programs/src/$SUBJECT_PROGRAM")"

if [[ " ${RANDOOP_FEATURES[*]} " =~ " GRT_FUZZING " ]]; then
  # If randoop features contain "GRT_FUZZING", use annotated subject program jar.
  ANNOTATED_JAR="$SCRIPT_DIR/../subject-programs/annotated-jars/$SUBJECT_PROGRAM.jar"
  if [ ! -f "$ANNOTATED_JAR" ]; then
    echo "${SCRIPT_NAME}: error: GRT_FUZZING enabled but annotated JAR not found: $ANNOTATED_JAR" >&2
    exit 2
  fi
  SRC_JAR=$(realpath "$ANNOTATED_JAR")
else
  # Else, use the original subject program jar.
  SRC_JAR=$(realpath "$SCRIPT_DIR/../subject-programs/jars/$SUBJECT_PROGRAM.jar")
fi

# Number of classes in given jar file.
NUM_CLASSES=$(jar -tf "$SRC_JAR" | grep -c '.class')

# Time limit for running the test generator.
if [[ -n "$TOTAL_TIME" ]]; then
  TIME_LIMIT="$TOTAL_TIME"
else
  TIME_LIMIT=$((NUM_CLASSES * SECONDS_PER_CLASS))
fi

echo "TIME_LIMIT: $TIME_LIMIT seconds"
echo

# Map subject programs to their source directories.
# Subject programs not listed here default to top-level source directory ($SRC_BASE_DIR).
declare -A program_src=(
  ["a4j-1.0b"]="/src/"
  ["asm-5.0.1"]="/src/main/java/"
  ["bcel-5.2"]="/src/java/"
  ["commons-codec-1.9"]="/src/main/java/"
  ["commons-cli-1.2"]="/src/java/"
  ["commons-collections4-4.0"]="/src/main/java/"
  ["commons-compress-1.8"]="/src/main/java/"
  ["commons-lang3-3.0"]="/src/main/java/"
  ["commons-math3-3.2"]="/src/main/java/"
  ["commons-primitives-1.0"]="/src/java/"
  ["dcParseArgs-10.2008"]="/src/"
  ["easymock-3.2"]="/easymock/src/main/java/"
  ["fixsuite-r48"]="/library/"
  ["guava-16.0.1"]="/src/"
  ["hamcrest-core-1.3"]="/hamcrest-core/src/main/java/"
  ["javassist-3.19"]="/src/main/"
  ["javax.mail-1.5.1"]="/src/main/java/"
  ["jaxen-1.1.6"]="/src/java/main/"
  ["jcommander-1.35"]="/src/main/java/"
  ["jdom-1.0"]="/src/java/"
  ["joda-time-2.3"]="/src/main/java/"
  ["JSAP-2.1"]="/src/java/"
  ["jvc-1.1"]="/src/"
  ["nekomud-r16"]="/src/"
  ["sat4j-core-2.3.5"]="/org.sat4j.core/src/main/java/"
  ["shiro-core-1.2.3"]="/core/src/main/java/"
  ["slf4j-api-1.7.12"]="/slf4j-api/src/main/java/"
  ["pmd-core-5.2.2"]="/pmd-core/src/main/java/"
)
JAVA_SRC_DIR=$SRC_BASE_DIR${program_src[$SUBJECT_PROGRAM]}

#===============================================================================
# Subject Program Specific Dependencies
#===============================================================================

setup_build_dir() {
  rm -rf "$SCRIPT_DIR/build/lib/$UUID"
  mkdir -p "$SCRIPT_DIR/build/lib/$UUID"
  copy_jars "$SRC_JAR"
}

download_jars() {
  for url in "$@"; do
    wget -P "$SCRIPT_DIR/build/lib/$UUID" "$url"
  done
}

copy_jars() {
  for path in "$@"; do
    cp -r "$path" "$SCRIPT_DIR/build/lib/$UUID"
  done
}

case "$SUBJECT_PROGRAM" in
  "a4j-1.0b")
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/jars/jox116.jar" \
      "$SRC_BASE_DIR/jars/log4j-1.2.4.jar"
    ;;
  "commons-compress-1.8")
    setup_build_dir
    download_jars "https://repo1.maven.org/maven2/org/tukaani/xz/1.5/xz-1.5.jar"
    ;;

  "easymock-3.2")
    setup_build_dir
    download_jars \
      "https://repo1.maven.org/maven2/com/google/dexmaker/dexmaker/1.0/dexmaker-1.0.jar" \
      "https://repo1.maven.org/maven2/org/objenesis/objenesis/1.3/objenesis-1.3.jar" \
      "https://repo1.maven.org/maven2/cglib/cglib-nodep/2.2.2/cglib-nodep-2.2.2.jar" \
      "https://repo1.maven.org/maven2/junit/junit/4.13.2/junit-4.13.2.jar"
    ;;

  "fixsuite-r48")
    # For EvoSuite, mutation analysis doesn't work if slf4j-log4j12-1.5.2.jar is on the classpath
    # However, Randoop needs this dependency.
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/lib/jdom.jar" \
      "$SRC_BASE_DIR/lib/log4j-1.2.15.jar" \
      "$SRC_BASE_DIR/lib/slf4j-api-1.5.0.jar" \
      "$SRC_BASE_DIR/lib/slf4j-log4j12-1.5.0.jar"
    ;;

  "guava-16.0.1")
    setup_build_dir
    download_jars "https://repo1.maven.org/maven2/com/google/code/findbugs/jsr305/3.0.2/jsr305-3.0.2.jar"
    ;;

  "javassist-3.19")
    setup_build_dir
    copy_jars "$JAVA_HOME/lib/tools.jar"
    ;;

  "jaxen-1.1.6")
    setup_build_dir
    download_jars \
      "https://repo1.maven.org/maven2/dom4j/dom4j/1.6.1/dom4j-1.6.1.jar" \
      "https://repo1.maven.org/maven2/jdom/jdom/1.0/jdom-1.0.jar" \
      "https://repo1.maven.org/maven2/xml-apis/xml-apis/1.3.02/xml-apis-1.3.02.jar" \
      "https://repo1.maven.org/maven2/xerces/xercesImpl/2.6.2/xercesImpl-2.6.2.jar" \
      "https://repo1.maven.org/maven2/xom/xom/1.0/xom-1.0.jar" \
      "https://repo1.maven.org/maven2/junit/junit/4.13.2/junit-4.13.2.jar"
    ;;

  "jdom-1.0")
    setup_build_dir
    copy_jars \
      "$MAJOR_HOME/lib/ant" \
      "$SRC_BASE_DIR/lib/xml-apis.jar" \
      "$SRC_BASE_DIR/lib/xerces.jar" \
      "$SRC_BASE_DIR/lib/jaxen-core.jar" \
      "$SRC_BASE_DIR/lib/jaxen-jdom.jar" \
      "$SRC_BASE_DIR/lib/saxpath.jar" \
      "$SCRIPT_DIR/../subject-programs/jars/jaxen-1.1.6.jar"
    ;;

  "joda-time-2.3")
    setup_build_dir
    download_jars "https://repo1.maven.org/maven2/org/joda/joda-convert/1.2/joda-convert-1.2.jar"
    ;;

  "JSAP-2.1")
    setup_build_dir
    copy_jars \
      "$MAJOR_HOME/lib/ant" \
      "$SRC_BASE_DIR/lib/ant.jar" \
      "$SRC_BASE_DIR/lib/xstream-1.1.2.jar" \
      "$SRC_BASE_DIR/lib/rundoc-0.11.jar" \
      "$SRC_BASE_DIR/lib/snip-0.11.jar"
    ;;

  "jvc-1.1")
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/lib/jsp-api-2.1.jar" \
      "$SRC_BASE_DIR/lib/junit-4.12.jar" \
      "$SRC_BASE_DIR/lib/log4j-1.2.15.jar" \
      "$SRC_BASE_DIR/lib/servlet-api-2.5.jar"
    ;;

  "nekomud-r16")
    # For EvoSuite, mutation analysis doesn't work if slf4j-log4j12-1.5.2.jar is on the classpath
    # However, Randoop needs this dependency.
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/lib/aspectjweaver.jar" \
      "$SRC_BASE_DIR/lib/cglib-nodep-2.1_3.jar" \
      "$SRC_BASE_DIR/lib/freemarker.jar" \
      "$SRC_BASE_DIR/lib/jcl-over-slf4j-1.5.2.jar" \
      "$SRC_BASE_DIR/lib/junit-4.12.jar" \
      "$SRC_BASE_DIR/lib/log4j-1.2.15.jar" \
      "$SRC_BASE_DIR/lib/slf4j-api-1.5.2.jar" \
      "$SRC_BASE_DIR/lib/spring-test.jar" \
      "$SRC_BASE_DIR/lib/spring.jar" \
      "$SRC_BASE_DIR/lib/slf4j-log4j12-1.5.2.jar"
    ;;

  "pmd-core-5.2.2")
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/pmd-core/lib/asm-9.7.jar"
    ;;

  "sat4j-core-2.3.5")
    setup_build_dir
    copy_jars \
      "$SRC_BASE_DIR/lib/commons-beanutils.jar" \
      "$SRC_BASE_DIR/lib/commons-cli.jar" \
      "$SRC_BASE_DIR/lib/commons-logging.jar" \
      "$SRC_BASE_DIR/lib/jchart2d-3.2.2.jar" \
      "$SRC_BASE_DIR/lib/mockito-all-1.9.5.jar"
    ;;

  "shiro-core-1.2.3")
    setup_build_dir
    download_jars \
      "https://repo1.maven.org/maven2/commons-beanutils/commons-beanutils/1.8.3/commons-beanutils-1.8.3.jar" \
      "https://repo1.maven.org/maven2/org/slf4j/slf4j-api/1.7.25/slf4j-api-1.7.25.jar" \
      "https://repo1.maven.org/maven2/org/slf4j/slf4j-simple/1.7.25/slf4j-simple-1.7.25.jar"
    ;;

  *)
    setup_build_dir
    ;;
esac

#===============================================================================
# Method Call Replacement Setup
#===============================================================================

# Path to the replacement and exclusion files for the replacecall agent.
# Each replacement file disables the default replacement of System.exit.  A subject program that has
# no replacement file of its own uses one that does only that.
REPLACEMENT_FILE_PATH="$SCRIPT_DIR/program-config/$SUBJECT_PROGRAM/replacecall-replacements.txt"
if [ ! -f "$REPLACEMENT_FILE_PATH" ]; then
  REPLACEMENT_FILE_PATH="$SCRIPT_DIR/program-config/replacecall-keep-exit.txt"
fi
EXCLUSION_FILE_PATH="$SCRIPT_DIR/program-config/$SUBJECT_PROGRAM/replacecall-exclusions.txt"

# Configure exclusions to avoid undesired behaviors during test generation.
# Map subject programs to their respective exclusion options.
declare -A exclusion_options=(
  # Do not wait for user input
  ["easymock-3.2"]="--dont-transform=$EXCLUSION_FILE_PATH"
  ["javax.mail-1.5.1"]="--dont-transform=$EXCLUSION_FILE_PATH"
)
REPLACECALL_COMMAND="$REPLACECALL_JAR=--replacement-file=$REPLACEMENT_FILE_PATH ${exclusion_options[$SUBJECT_PROGRAM]:-}"

#===============================================================================
# Test generator command configuration
#===============================================================================
RANDOOP_CLASSPATH="$(echo "$SCRIPT_DIR/build/lib/$UUID/"*.jar | tr ' ' ':')"
TARGET_JAR="$SCRIPT_DIR/build/lib/$UUID/$SUBJECT_PROGRAM.jar"

RANDOOP_BASE_COMMAND=(
  java
  -Xbootclasspath/a:"$JACOCO_AGENT_JAR:$REPLACECALL_JAR"
  -javaagent:"$JACOCO_AGENT_JAR"
  -javaagent:"$REPLACECALL_COMMAND"
  -classpath "$RANDOOP_CLASSPATH:$RANDOOP_JAR:$CHECKER_QUAL_JAR"
  randoop.main.Main
  gentests
  --testjar="$TARGET_JAR"
  --time-limit="$TIME_LIMIT"
  --deterministic=false
  --no-error-revealing-tests=true
  --randomseed=0
  "${EXPANDED_FEATURE_FLAGS[@]}"
)

# Add special command suffixes for specific subject programs
declare -A command_suffix=(
  # Specify valid inputs to prevent infinite loops during test generation/execution
  ["ClassViewer-5.0.5b"]="--specifications=$SCRIPT_DIR/program-specs/ClassViewer-5.0.5b-specs.json --omit-methods=^(com\.jstevh\.viewer\.ClassViewer\.callBrowser\(java\.lang\.String\)|com\.jstevh\.tools\.StringTools\.removeStrings\(java\.lang\.String,java\.lang\.String\[\]\))$"
  ["commons-cli-1.2"]="--specifications=$SCRIPT_DIR/program-specs/commons-cli-1.2-specs.json --usethreads=true"
  ["commons-lang3-3.0"]="--specifications=$SCRIPT_DIR/program-specs/commons-lang3-3.0-specs.json --omit-methods=^org\.apache\.commons\.lang3\.exception\.ContextedRuntimeException\.(setContextValue|addContextValue)\(.*\)$|^org\.apache\.commons\.lang3\.exception\.ContextedException\.(setContextValue|addContextValue)\(.*\)$"
  ["guava-16.0.1"]="--specifications=$SCRIPT_DIR/program-specs/guava-16.0.1-specs.json --usethreads=true"
  ["jaxen-1.1.6"]="--specifications=$SCRIPT_DIR/program-specs/jaxen-1.1.6-specs.json"

  # Randoop generates bad sequences for handling webserver lifecycle, don't test them
  ["javassist-3.19"]="--specifications=$SCRIPT_DIR/program-specs/javassist-3.19-specs.json --omit-methods=^javassist\.tools\.web\.Webserver\.run\(\)$|^javassist\.tools\.rmi\.AppletServer\.run\(\)$|^javassist\.tools\.rmi\.ObjectImporter\.(call|setHttpProxy|lookupObject|getObject)\(.*\)$|^javassist\.tools\.reflect\.Reflection\.(rebuildClassFile|start|makeReflective)\(.*\)$|^javassist\.URLClassPath\.fetchClass\(.*\)$|^javassist\.CtClassType\.getFields\(\)$|^javassist\.CtClass\.(addConstructor|addField|addMethod|addInterface|setAttribute|setModifiers|setSuperclass|defrost|freeze|prune|toBytecode|writeFile|toClass|subclassOf)\(.*\)$|^javassist\.CtBehavior\.(addParameter|addLocalVariable|setBody|insertBefore|insertAfter|setModifiers|setAttribute)\(.*\)$|^javassist\.ClassPool\.(makeClass|makeInterface)\(.*\)$ --omit-field=javassist.CtClass.byteType --omit-field=javassist.CtClass.shortType --omit-field=javassist.CtClass.charType --omit-field=javassist.CtClass.intType --omit-field=javassist.CtClass.longType --omit-field=javassist.CtClass.floatType --omit-field=javassist.CtClass.doubleType --omit-field=javassist.CtClass.booleanType --omit-field=javassist.CtClass.voidType --omit-field=javassist.ClassPool.childFirstLookup"
  # PrintStream.close() is called to close System.out during Randoop test generation.
  # This will interrupt the test generation process. Omit the close() method.
  ["javax.mail-1.5.1"]="--omit-methods=^java\.io\.PrintStream\.close\(\)$|^java\.io\.FilterOutputStream\.close\(\)$|^java\.io\.OutputStream\.close\(\)$|^com\.sun\.mail\.util\.BASE64EncoderStream\.close\(\)$|^com\.sun\.mail\.util\.QEncoderStream\.close\(\)$|^com\.sun\.mail\.util\.QPEncoderStream\.close\(\)$|^com\.sun\.mail\.util\.UUEncoderStream\.close\(\)$ --usethreads=true"
  # JDOMAbout cannot be found during test.compile.
  ["jdom-1.0"]="--omit-classes=^JDOMAbout$"

  # Long execution time due to excessive computation for some inputs.
  # Specify input range to reduce computation and test execution time.
  ["bcel-5.2"]="--specifications=$SCRIPT_DIR/program-specs/bcel-5.2-specs.json"
  ["commons-collections4-4.0"]="--specifications=$SCRIPT_DIR/program-specs/commons-collections4-4.0-specs.json --omit-methods=^org\.apache\.commons\.collections4\.IteratorUtils\.getIterator\(java\.lang\.Object\)$|^org\.apache\.commons\.collections4\.MapUtils\.getMap\(java\.util\.Map,java\.lang\.Object\)$|^org\.apache\.commons\.collections4\.MapUtils\.getMap\(java\.util\.Map,java\.lang\.Object,java\.util\.Map\)$"
  # Force termination if a test case takes too long to execute
  ["commons-math3-3.2"]="--specifications=$SCRIPT_DIR/program-specs/commons-math3-3.2-specs.json --usethreads=true"
  ["nekomud-r16"]="--omit-methods=^net\.sourceforge\.nekomud\.service\.NetworkService\.stop\(\)$"
  ["sat4j-core-2.3.5"]="--specifications=$SCRIPT_DIR/program-specs/sat4j-core-2.3.5-specs.json --omit-methods=^org\.sat4j\.minisat\.constraints\.cnf\.OriginalBinaryClause\.toConstraint\(\)$|^org\.sat4j\.minisat\.constraints\.card\.AtLeast\.learnt\(\)$|^org\.sat4j\.minisat\.core\..*\.setRestartStrategy\(.*\)$|^org\.sat4j\.minisat\.restarts\..*\.(onBackjumpToRootLevel|onRestart|newConflict)\(\)$ --usethreads=true"
  ["shiro-core-1.2.3"]="--omit-classes=^org\.apache\.shiro\.mgt\.DefaultSecurityManager$|^org\.apache\.shiro\.session\.mgt\.DefaultSessionManager$"
  ["slf4j-api-1.7.12"]="--omit-methods=^org1\.slf4j\.LoggerFactory\.(getLogger|getILoggerFactory)\(.*\)$"
  ["tiny-sql-2.26"]="--specifications=$SCRIPT_DIR/program-specs/tiny-sql-2.26-specs.json"
)

# Check if the environment is headless. If it is, we can't use the spec for fixsuite-r48 due to initialization errors.
if [ -z "$DISPLAY" ] && [ "$SUBJECT_PROGRAM" == "fixsuite-r48" ]; then
  echo "Running in headless mode. Avoiding spec for fixsuite-r48..."
else
  # Only add fixsuite-r48 specification if not headless
  command_suffix["fixsuite-r48"]="--specifications=$SCRIPT_DIR/program-specs/fixsuite-r48-specs.json --omit-classes=^org\.fixsuite\.message\.LibrarySuite$"
fi

if [[ -n "${command_suffix[$SUBJECT_PROGRAM]}" ]]; then
  # shellcheck disable=SC2206
  suffix_parts=(${command_suffix[$SUBJECT_PROGRAM]})
  RANDOOP_BASE_COMMAND+=("${suffix_parts[@]}")
fi

#===============================================================================
# Build System Preparation
#===============================================================================
echo "Using ${Generator} to generate tests."
echo

# Create the experiment results CSV file with a header row if it doesn't already exist.
mkdir -p "$SCRIPT_DIR/results"
append_csv \
  "$SCRIPT_DIR/results/$RESULTS_CSV" \
  "Version,FileName,TimeLimit,Seed,InstructionCoverage,BranchCoverage,MutationScore" \
  true

#===============================================================================
# Test Generation & Execution
#===============================================================================

# shellcheck disable=SC2034 # i counts iterations but is not otherwise used.
for i in $(seq 1 "$NUM_LOOP"); do

  # This suffix is unique to each instance of this script. We use it to prevent concurrency issues between processes.
  FEATURE_SUFFIX=$(
    IFS='+'
    echo "${RANDOOP_FEATURES[*]}"
  )
  FILE_SUFFIX="$SUBJECT_PROGRAM-$FEATURE_SUFFIX-$UUID"

  # Test directory for each iteration.
  TEST_DIRECTORY="$SCRIPT_DIR/build/$generator-tests/$FILE_SUFFIX"
  rm -rf "$TEST_DIRECTORY"
  mkdir -p "$TEST_DIRECTORY"

  # Jacoco directory for each iteration
  COVERAGE_DIRECTORY="$SCRIPT_DIR/build/target/$FILE_SUFFIX"
  rm -rf "$COVERAGE_DIRECTORY"
  mkdir -p "$COVERAGE_DIRECTORY"

  # Result directory for each test generation and execution.
  RESULT_DIR="$SCRIPT_DIR/results/$FILE_SUFFIX"
  rm -rf "$RESULT_DIR"
  mkdir -p "$RESULT_DIR"

  # If the REDIRECT flag is set, redirect all output to a log file.
  if [[ "$REDIRECT" -eq 1 ]]; then
    touch "$RESULT_DIR"/mutation_output.txt
    echo "Redirecting output to $RESULT_DIR/mutation_output.txt..."
    exec 3>&1 4>&2
    exec 1>> "$RESULT_DIR"/mutation_output.txt 2>&1
  fi

  # We cd into the result directory (which is unique to each execution
  # of this script) because Randoop generates `jacoco.exec` in the
  # directory in which it is run. Otherwise, there would be a
  # concurrency issue since multiple runs will output a jacoco file to
  # the exact same spot.
  cd "$RESULT_DIR"

  GENERATOR_COMMAND=(
    "${RANDOOP_BASE_COMMAND[@]}"
    --junit-output-dir="$TEST_DIRECTORY"
  )

  "${GENERATOR_COMMAND[@]}"

  # Remove jacoco.exec file generated by Randoop
  rm -rf "$RESULT_DIR/jacoco.exec"

  # After test generation, for JSAP-2.1, we need to remove the ant.jar from the classpath
  if [[ "$SUBJECT_PROGRAM" == "JSAP-2.1" ]]; then
    rm "$SCRIPT_DIR/build/lib/$UUID/ant.jar"
  fi

  #===============================================================================
  # Coverage & Mutation Analysis
  #===============================================================================

  buildfile="build-$generator.xml"

  echo
  echo "Compiling and mutating subject program..."
  if [[ "$VERBOSE" -eq 1 ]]; then
    echo compile.mutation command:
    echo "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dmutator="mml:$MAJOR_HOME/mml/all.mml.bin" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.mutation
    echo compile.jacoco command:
    echo "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dmutator="mml:$MAJOR_HOME/mml/all.mml.bin" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.jacoco
  fi
  echo
  "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dmutator="mml:$MAJOR_HOME/mml/all.mml.bin" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.mutation
  "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dmutator="mml:$MAJOR_HOME/mml/all.mml.bin" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.jacoco

  PYTHON_EXECUTABLE=$(command -v python3 2> /dev/null || command -v python 2> /dev/null)
  if [ -z "$PYTHON_EXECUTABLE" ]; then
    echo "Error: Python is not installed." >&2
    exit 2
  fi
  "$PYTHON_EXECUTABLE" "$SCRIPT_DIR"/trim_mutants.py "$RESULT_DIR/mutants.log"

  echo
  echo "Compiling tests..."
  if [[ "$VERBOSE" -eq 1 ]]; then
    echo compile.mutation.tests command:
    echo "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.mutation.tests
    echo compile.jacoco.tests command:
    echo "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.jacoco.tests
  fi
  echo
  "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.mutation.tests
  "$MAJOR_HOME"/bin/ant -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" compile.jacoco.tests

  echo
  echo "Running tests with coverage..."
  if [[ "$VERBOSE" -eq 1 ]]; then
    echo command:
    echo "$MAJOR_HOME"/bin/"$ANT" -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" test
  fi
  echo
  "$MAJOR_HOME"/bin/"$ANT" -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dsrc="$JAVA_SRC_DIR" -Dtargetdir="$COVERAGE_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" test

  java -jar "$JACOCO_CLI_JAR" report "$RESULT_DIR/jacoco.exec" --classfiles "$COVERAGE_DIRECTORY/classes" --sourcefiles "$JAVA_SRC_DIR" --csv "$RESULT_DIR"/report.csv

  # Calculate Instruction Coverage
  inst_missed=$(awk -F, 'NR>1 {sum+=$4} END {print sum}' "$RESULT_DIR"/report.csv)
  inst_covered=$(awk -F, 'NR>1 {sum+=$5} END {print sum}' "$RESULT_DIR"/report.csv)
  instruction_coverage=$(echo "scale=4; $inst_covered / ($inst_missed + $inst_covered) * 100" | bc)
  instruction_coverage=$(printf "%.2f" "$instruction_coverage")

  # Calculate Branch Coverage
  branch_missed=$(awk -F, 'NR>1 {sum+=$6} END {print sum}' "$RESULT_DIR"/report.csv)
  branch_covered=$(awk -F, 'NR>1 {sum+=$7} END {print sum}' "$RESULT_DIR"/report.csv)
  branch_coverage=$(echo "scale=4; $branch_covered / ($branch_missed + $branch_covered) * 100" | bc)
  branch_coverage=$(printf "%.2f" "$branch_coverage")

  # For hamcrest-core-1.3, we need to run the generated tests with EvoSuite's
  # runner in order for mutation analysis to properly work. Randoop-generated
  # tests may report 0 mutants covered during mutation analysis due to issues
  # with test detection, static state handling, or instrumentation.  This
  # script modifies the tests to run with the EvoSuite runner, which ensures
  # proper isolation and compatibility for accurate mutant coverage.

  if [ "$SUBJECT_PROGRAM" == "hamcrest-core-1.3" ]; then
    "$PYTHON_EXECUTABLE" "$SCRIPT_DIR"/convert_test_runners.py "$TEST_DIRECTORY" --mode randoop-to-evosuite
  fi

  # Run mutation analysis unless -s flag is set
  if [[ "$SKIP_MUTATION" -eq 0 ]]; then
    echo
    echo "Running tests with mutation analysis..."
    if [[ "$VERBOSE" -eq 1 ]]; then
      echo command:
      echo "$MAJOR_HOME"/bin/"$ANT" -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" mutation.test
    fi
    echo
    "$MAJOR_HOME"/bin/"$ANT" -f "$SCRIPT_DIR"/program-config/"$1"/${buildfile} -Dbasedir="$SCRIPT_DIR" -Dbindir="$SCRIPT_DIR/build/bin/$FILE_SUFFIX" -Dresultdir="$RESULT_DIR" -Dtest="$TEST_DIRECTORY" -Dlibdir="$SCRIPT_DIR/build/lib/$UUID" mutation.test

    # Calculate Mutation Score
    mutants_generated=$(awk -F, 'NR==2 {print $2}' "$RESULT_DIR"/summary.csv)
    mutants_killed=$(awk -F, 'NR==2 {print $4}' "$RESULT_DIR"/summary.csv)
    mutation_score=$(echo "scale=4; $mutants_killed / $mutants_generated * 100" | bc)
    mutation_score=$(printf "%.2f" "$mutation_score")
  else
    echo
    echo "Skipping mutation analysis (use -s flag)."
    mutation_score="N/A"
  fi

  echo "Instruction Coverage: $instruction_coverage%"
  echo "Branch Coverage: $branch_coverage%"
  echo "Mutation Score: $mutation_score%"

  # Determine time limit to log: use TOTAL_TIME if specified, otherwise use SECONDS_PER_CLASS.
  if [[ -n "$TOTAL_TIME" ]]; then
    LOGGED_TIME="$TOTAL_TIME"
  else
    LOGGED_TIME="$SECONDS_PER_CLASS"
  fi
  row="$FEATURE_SUFFIX,$(basename "$SRC_JAR"),$LOGGED_TIME,0,$instruction_coverage,$branch_coverage,$mutation_score"
  # $RESULTS_CSV is updated under an exclusive flock via a dedicated fd to prevent interleaving.
  append_csv \
    "$SCRIPT_DIR/results/$RESULTS_CSV" \
    "Version,FileName,TimeLimit,Seed,InstructionCoverage,BranchCoverage,MutationScore" \
    "echo \"$row\""

  # Copy the test suites to results directory
  echo "Copying test suites to results directory..."
  cp -r "$TEST_DIRECTORY" "$RESULT_DIR"

  if [[ "$REDIRECT" -eq 1 ]]; then
    exec 1>&3 2>&4
    exec 3>&- 4>&-
  fi

  cd "$SCRIPT_DIR"
done

#===============================================================================
# Build System Cleanup
#===============================================================================

echo "Restoring $JAVA_SRC_DIR to main branch"
# switch to main branch (may already be there)
(
  cd "$JAVA_SRC_DIR"
  git checkout main 1> /dev/null
)
