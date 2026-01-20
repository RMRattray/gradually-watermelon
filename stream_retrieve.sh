#!/bin/bash
###################################
## Spotify data scraping script ##
#############################################################################
# Brief description:
# This script is intended to help populate a MySQL database with information
# regarding Spotify music, including stream counts.
#############################################################################
# Long description:
# This script queries the MySQL database for tracks that need stream counts
# updated, then uses curl to visit each track's Spotify page and extract
# the stream count. The stream counts are then uploaded back to the database.
##############################################################################

# Function to get stream count from Spotify page using curl
get_stream_count() {
    local track_id=$1
    local url="https://open.spotify.com/track/${track_id}"
    
    # Fetch the page with curl
    local page_content=$(curl -s "$url")
    
    # Extract stream count using sed (portable approach)
    # Pattern: "playcount"[^<>]*>([\d,]*)</span>
    local stream_count=$(echo "$page_content" | sed -n 's/.*"playcount"[^<>]*>\([0-9,]*\)<\/span>.*/\1/p' | head -1)
    
    # If no match found, check if page loaded (has data-encore-id="text">)
    if [ -z "$stream_count" ]; then
        if echo "$page_content" | grep -q 'data-encore-id="text">'; then
            # Page loaded but no playcount: likely <1000 streams
            echo "999"
        else
            # Page didn't load properly
            echo "0"
        fi
    else
        # Remove commas from the number
        echo "$stream_count" | tr -d ','
    fi
}

# MySQL connection details (read from mysql_login.xml if available, or use defaults)
# Note: You may need to adjust this based on your mysql_login.xml format
# For now, we'll assume credentials are stored in environment variables or a config file
MYSQL_HOST="${MYSQL_HOST:-nationalrecordingregistry.net}"
MYSQL_DB="${MYSQL_DB:-czyxxrsk_spotify_main}"
MYSQL_USER="${MYSQL_USER:-}"
MYSQL_PASS="${MYSQL_PASS:-}"

# Build mysql command
# Note: If password is provided, it will be passed via -p (will prompt) or via environment
# For automated scripts, consider using mysql_config_editor or ~/.my.cnf
MYSQL_CMD="mysql -h ${MYSQL_HOST}"
if [ -n "$MYSQL_USER" ]; then
    MYSQL_CMD="${MYSQL_CMD} -u ${MYSQL_USER}"
fi
if [ -n "$MYSQL_PASS" ]; then
    MYSQL_CMD="${MYSQL_CMD} -p${MYSQL_PASS}"
fi
MYSQL_CMD="${MYSQL_CMD} ${MYSQL_DB}"

##########################################
# STEP 1. Get addrs

GATHERING_QUERY="SELECT trax.addr FROM trax WHERE (trax.streams = 0 AND NOW() - trax.updated > 1000000 ) OR NOW() - trax.updated > 14000000 LIMIT 25"

# Get list of track addresses
response=$(echo "$GATHERING_QUERY" | $MYSQL_CMD -s -N)
# Count non-empty lines
l=$(echo "$response" | grep -v '^$' | wc -l)

if [ -z "$response" ] || [ "$l" -eq 0 ]; then
    echo "No tracks to process."
    exit 0
fi

echo "Read in $l tracks."

# Create temporary table
echo "CREATE TEMPORARY TABLE tmpStreams (addr CHAR(22), streams BIGINT);" | $MYSQL_CMD

total=0

# Process tracks in batches
while [ "$l" -gt 0 ]; do
    ##########################################
    # STEP 2. Get stream counts for every track using curl
    
    echo "Fetching stream counts using curl..."
    
    # Process each track
    idx=0
    declare -a stream_counts
    declare -a track_addrs
    
    while IFS= read -r addr; do
        if [ -z "$addr" ]; then
            continue
        fi
        
        track_addrs[$idx]=$addr
        echo -n "Processing track $((idx+1))/$l: $addr... "
        stream_counts[$idx]=$(get_stream_count "$addr")
        echo "${stream_counts[$idx]}"
        
        idx=$((idx + 1))
        
        # Small delay to avoid overwhelming the server
        sleep 0.5
    done <<< "$response"
    
    if [ ${#stream_counts[@]} -lt $l ]; then
        echo "Failed to read stream counts.  Exiting."
        exit 1
    fi
    
    echo "Stream counts read.  Beginning data transfer to MySQL"
    
    ##########################################
    # STEP 3. Upload to MySQL
    
    # Clear temporary table
    echo "DELETE FROM tmpStreams;" | $MYSQL_CMD
    
    # Insert stream counts into temporary table
    for i in "${!stream_counts[@]}"; do
        addr="${track_addrs[$i]}"
        streams="${stream_counts[$i]}"
        echo "INSERT INTO tmpStreams (addr, streams) VALUES (\"$addr\", $streams);" | $MYSQL_CMD
    done
    
    # Update main table and get affected rows count
    # ROW_COUNT() must be in the same statement as the UPDATE
    update_result=$($MYSQL_CMD -e "UPDATE trax JOIN tmpStreams ON trax.addr = tmpStreams.addr SET trax.streams = tmpStreams.streams, trax.updated = NOW() WHERE tmpStreams.streams >= trax.streams; SELECT ROW_COUNT();" -s -N 2>/dev/null)
    update_count=$(echo "$update_result" | tail -1)
    # Handle case where update_count might be empty or non-numeric
    if [ -z "$update_count" ] || ! [[ "$update_count" =~ ^[0-9]+$ ]]; then
        update_count=0
    fi
    total=$((total + update_count))
    echo "Updated $total tracks."
    
    # Get next batch
    response=$(echo "$GATHERING_QUERY" | $MYSQL_CMD -s -N)
    l=$(echo "$response" | grep -v '^$' | wc -l)
    echo "Read in $l tracks."
done

echo "Script finished successfully."
