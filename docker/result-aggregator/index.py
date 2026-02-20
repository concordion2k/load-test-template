import boto3
import json
import gzip
import tempfile
import os
import queue
import threading
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from collections import defaultdict

s3 = boto3.client('s3')

# Temp directory for large file processing
TEMP_DIR = os.environ.get('TEMP_DIR', '/tmp')


def handler(event, context):
    """
    Aggregate JMeter results from multiple containers and generate HTML report.

    Processes JTL files in a streaming fashion to handle large-scale tests
    (hundreds of containers, tens of millions of samples) without running
    out of memory.

    Expected event:
    {
        "testId": "gh-123456",
        "bucket": "load-test-bucket",
        "containerCount": 50,
        "threadsPerContainer": 2000,
        "rampup": 300,
        "duration": 600,
        "regionsConfig": {"us-east-1": 100, "us-east-2": 100, ...}
    }
    """
    test_id = event['testId']
    bucket = event['bucket']
    container_count = event.get('containerCount', 1)
    threads_per_container = event.get('threadsPerContainer', 0)
    rampup = event.get('rampup', 0)
    duration = event.get('duration', 0)
    regions_config = event.get('regionsConfig', {})

    # Calculate total containers and threads across all regions
    if regions_config:
        total_containers = sum(regions_config.values())
        total_threads = total_containers * threads_per_container if threads_per_container else 0
    else:
        total_containers = container_count
        total_threads = container_count * threads_per_container if threads_per_container else 0

    print(f"Aggregating results for test {test_id} from {total_containers} containers across {len(regions_config) if regions_config else 1} region(s)")

    # List all result files for this test
    possible_prefixes = [
        f"results/{test_id}/",
        f"results/{test_id}/raw/"
    ]

    all_jtl_keys = []
    for prefix in possible_prefixes:
        try:
            paginator = s3.get_paginator('list_objects_v2')
            for page in paginator.paginate(Bucket=bucket, Prefix=prefix):
                if 'Contents' in page:
                    for obj in page['Contents']:
                        if (obj['Key'].endswith('.jtl') or obj['Key'].endswith('.jtl.gz')) and 'combined' not in obj['Key']:
                            all_jtl_keys.append(obj['Key'])
        except Exception as e:
            print(f"Error listing {prefix}: {e}")

    if not all_jtl_keys:
        return {
            'statusCode': 404,
            'body': f'No results found for test {test_id}'
        }

    print(f"Found {len(all_jtl_keys)} JTL files")

    try:
        # Process JTL files with parallel S3 downloads.
        # A thread pool downloads and decompresses files, feeding a bounded queue.
        # The main thread consumes from the queue: writing combined JTL to disk
        # and collecting stats. The bounded queue (maxsize) limits memory to
        # ~10 decompressed files at a time (~0.5-2 GB), well within the 30 GB limit.
        DOWNLOAD_WORKERS = 20
        QUEUE_MAXSIZE = 10

        stats_collector = StatsCollector()
        header = None
        files_processed = 0
        download_errors = []

        # Bounded queue: (key, lines) tuples. Blocks producers when full.
        file_queue = queue.Queue(maxsize=QUEUE_MAXSIZE)
        SENTINEL = None  # Signals all downloads are done

        def download_file(key):
            """Download and decompress a single JTL file from S3. Returns lines list."""
            try:
                # Each thread gets its own S3 client to avoid connection contention
                thread_s3 = boto3.client('s3')
                result = thread_s3.get_object(Bucket=bucket, Key=key)
                raw_content = result['Body'].read()

                if key.endswith('.gz'):
                    content = gzip.decompress(raw_content).decode('utf-8')
                else:
                    content = raw_content.decode('utf-8')

                del raw_content
                lines = content.split('\n')
                del content
                return lines
            except Exception as e:
                print(f"Error downloading {key}: {e}")
                return None

        def producer():
            """Download files in parallel and feed them into the queue in order."""
            with ThreadPoolExecutor(max_workers=DOWNLOAD_WORKERS) as executor:
                # Submit all downloads, preserving order
                futures = [(key, executor.submit(download_file, key)) for key in all_jtl_keys]
                for key, future in futures:
                    try:
                        lines = future.result()
                        if lines is not None:
                            # Blocks if queue is full (backpressure on downloads)
                            file_queue.put((key, lines))
                        else:
                            download_errors.append(key)
                    except Exception as e:
                        print(f"Error in download future for {key}: {e}")
                        download_errors.append(key)
            # Signal that all downloads are done
            file_queue.put(SENTINEL)

        # Start producer thread
        producer_thread = threading.Thread(target=producer, daemon=True)
        producer_thread.start()

        combined_path = os.path.join(TEMP_DIR, f"combined-{test_id}.jtl")
        with open(combined_path, 'w') as combined_file:
            while True:
                item = file_queue.get()
                if item is SENTINEL:
                    break

                key, lines = item
                try:
                    if not lines:
                        continue

                    # Write header once
                    if header is None:
                        header = lines[0].strip()
                        if header:
                            combined_file.write(header + '\n')

                    # Write data lines to disk + collect stats
                    file_samples = 0
                    for line in lines[1:]:
                        line = line.strip()
                        if not line:
                            continue
                        combined_file.write(line + '\n')
                        stats_collector.add_sample(line)
                        file_samples += 1

                    del lines  # Free the lines list

                    files_processed += 1
                    if files_processed % 10 == 0 or files_processed == len(all_jtl_keys):
                        print(f"Processed {files_processed}/{len(all_jtl_keys)} files ({stats_collector.total_samples:,} samples so far)")
                    else:
                        print(f"Processed file {files_processed}: {key} ({file_samples:,} samples)")
                except Exception as e:
                    print(f"Error processing {key}: {e}")

        producer_thread.join()

        if download_errors:
            print(f"WARNING: {len(download_errors)} files failed to download")

        if stats_collector.total_samples == 0:
            _cleanup_temp(combined_path)
            return {
                'statusCode': 404,
                'body': 'No valid samples found in JTL files'
            }

        print(f"Total samples collected: {stats_collector.total_samples:,}")
        print(f"Combined JTL size: {os.path.getsize(combined_path) / (1024*1024):.1f} MB")

        # Upload combined JTL (compress if large)
        combined_key = f"results/{test_id}/combined/results.jtl"
        combined_size = os.path.getsize(combined_path)
        if combined_size > 10 * 1024 * 1024:  # >10MB, compress
            compressed_path = combined_path + '.gz'
            print(f"Compressing combined JTL ({combined_size / (1024*1024):.1f} MB)...")
            with open(combined_path, 'rb') as f_in:
                with gzip.open(compressed_path, 'wb', compresslevel=6) as f_out:
                    while True:
                        chunk = f_in.read(8 * 1024 * 1024)  # 8MB chunks
                        if not chunk:
                            break
                        f_out.write(chunk)
            print(f"Compressed to {os.path.getsize(compressed_path) / (1024*1024):.1f} MB")
            combined_key += '.gz'
            _upload_file(bucket, combined_key, compressed_path, 'application/gzip')
            _cleanup_temp(compressed_path)
        else:
            _upload_file(bucket, combined_key, combined_path, 'text/csv')

        _cleanup_temp(combined_path)

        # Calculate final statistics
        stats = stats_collector.finalize(total_containers)

        # Build test config for report
        test_config = {
            'container_count': total_containers,
            'threads_per_container': threads_per_container,
            'total_threads': total_threads,
            'rampup': rampup,
            'duration': duration,
            'regions': regions_config
        }

        # Generate HTML report
        html_report = generate_html_report(test_id, stats, test_config)

        # Upload HTML report
        html_key = f"results/{test_id}/report.html"
        s3.put_object(
            Bucket=bucket,
            Key=html_key,
            Body=html_report,
            ContentType='text/html'
        )

        # Write JSON summary
        summary = {
            'testId': test_id,
            'timestamp': datetime.utcnow().isoformat(),
            'testConfig': {
                'containersUsed': total_containers,
                'threadsPerContainer': threads_per_container,
                'totalThreads': total_threads,
                'rampupSeconds': rampup,
                'durationSeconds': duration,
                'regions': {region: {'containers': count, 'threads': count * threads_per_container} for region, count in regions_config.items()} if regions_config else {}
            },
            'filesProcessed': files_processed,
            'totalSamples': stats['total_samples'],
            'successCount': stats['success_count'],
            'errorCount': stats['error_count'],
            'errorRate': stats['error_rate'],
            'averageLatencyMs': stats['avg_latency'],
            'p50LatencyMs': stats['p50'],
            'p90LatencyMs': stats['p90'],
            'p95LatencyMs': stats['p95'],
            'p99LatencyMs': stats['p99'],
            'minLatencyMs': stats['min_latency'],
            'maxLatencyMs': stats['max_latency'],
            'throughputPerSec': stats['throughput'],
            'combinedResultsKey': combined_key,
            'htmlReportKey': html_key,
            'requestBreakdown': stats['per_request']
        }

        summary_key = f"results/{test_id}/summary.json"
        s3.put_object(
            Bucket=bucket,
            Key=summary_key,
            Body=json.dumps(summary, indent=2),
            ContentType='application/json'
        )

        print(f"Summary: {json.dumps(summary, default=str)}")

        return {
            'statusCode': 200,
            'body': summary
        }

    except Exception as e:
        print(f"Error aggregating results: {str(e)}")
        import traceback
        traceback.print_exc()
        return {
            'statusCode': 500,
            'body': str(e)
        }


def _upload_file(bucket, key, file_path, content_type):
    """Upload a local file to S3 using multipart for large files."""
    from boto3.s3.transfer import TransferConfig
    config = TransferConfig(
        multipart_threshold=50 * 1024 * 1024,  # 50MB
        multipart_chunksize=25 * 1024 * 1024,   # 25MB chunks
    )
    print(f"Uploading {file_path} to s3://{bucket}/{key}...")
    s3.upload_file(
        file_path, bucket, key,
        Config=config,
        ExtraArgs={'ContentType': content_type}
    )


def _cleanup_temp(path):
    """Remove a temp file if it exists."""
    try:
        os.remove(path)
    except OSError:
        pass


class StatsCollector:
    """
    Collects statistics from JTL samples in a memory-efficient way.

    Instead of storing full sample dicts, we only keep:
    - All latency values as a flat list of ints (~8 bytes each)
    - Per-label counters and latency lists
    - Timestamp min/max for throughput calculation
    - Response time distribution buckets (computed on the fly)
    """

    DISTRIBUTION_BUCKETS = [0, 100, 200, 300, 500, 1000, 2000, 5000, 10000]

    def __init__(self):
        self.total_samples = 0
        self.success_count = 0
        self.error_count = 0
        self.latency_sum = 0
        self.min_latency = float('inf')
        self.max_latency = 0
        self.min_timestamp = float('inf')
        self.max_timestamp = 0

        # All latencies for percentile calculation (ints, ~8 bytes each)
        self.all_latencies = []

        # Response time distribution (bucketed on the fly)
        self.distribution = [0] * (len(self.DISTRIBUTION_BUCKETS))  # last bucket is >10s

        # Per-request stats (lightweight counters + latency lists)
        self.per_request = defaultdict(lambda: {
            'latencies': [],
            'success': 0,
            'error': 0,
            'response_codes': defaultdict(int)
        })

        # Error tracking: {label: {code_msg: {'count': N, 'sample_message': str}}}
        self.error_breakdown = defaultdict(lambda: defaultdict(lambda: {'count': 0, 'sample_message': ''}))

    def add_sample(self, line):
        """Parse a JTL line and collect stats. Keeps no reference to the line."""
        try:
            fields = line.split(',')
            if len(fields) < 8:
                return

            timestamp = int(fields[0]) if fields[0].isdigit() else 0
            elapsed = int(fields[1]) if fields[1].isdigit() else 0
            label = fields[2]
            response_code = fields[3]
            response_message = fields[4]
            success = fields[7].lower() == 'true'
            failure_message = fields[8][:100] if len(fields) > 8 else ''

            self.total_samples += 1
            self.latency_sum += elapsed
            self.all_latencies.append(elapsed)

            if elapsed < self.min_latency:
                self.min_latency = elapsed
            if elapsed > self.max_latency:
                self.max_latency = elapsed

            if timestamp > 0:
                if timestamp < self.min_timestamp:
                    self.min_timestamp = timestamp
                if timestamp > self.max_timestamp:
                    self.max_timestamp = timestamp

            if success:
                self.success_count += 1
            else:
                self.error_count += 1
                code_msg = f"{response_code} - {response_message}"
                entry = self.error_breakdown[label][code_msg]
                entry['count'] += 1
                if not entry['sample_message']:
                    entry['sample_message'] = failure_message

            # Distribution bucket
            bucketed = False
            for i, threshold in enumerate(self.DISTRIBUTION_BUCKETS):
                if i == 0:
                    continue
                if elapsed < threshold:
                    self.distribution[i - 1] += 1
                    bucketed = True
                    break
            if not bucketed:
                self.distribution[-1] += 1  # >10s bucket

            # Per-request tracking
            req = self.per_request[label]
            req['latencies'].append(elapsed)
            if success:
                req['success'] += 1
            else:
                req['error'] += 1
            req['response_codes'][response_code] += 1

        except Exception:
            pass

    def finalize(self, container_count):
        """Calculate final statistics from collected data."""
        if not self.total_samples:
            return {}

        # Sort all latencies for percentile calculation
        print(f"Sorting {len(self.all_latencies):,} latencies for percentile calculation...")
        self.all_latencies.sort()

        def percentile(data, p):
            if not data:
                return 0
            k = (len(data) - 1) * (p / 100)
            f = int(k)
            c = f + 1 if f + 1 < len(data) else f
            return data[f] + (data[c] - data[f]) * (k - f) if c != f else data[f]

        # Throughput
        if self.max_timestamp > self.min_timestamp:
            duration_sec = (self.max_timestamp - self.min_timestamp) / 1000
            throughput = self.total_samples / duration_sec
        else:
            throughput = 0

        # Per-request stats
        per_request_stats = {}
        for label, data in self.per_request.items():
            sorted_samples = sorted(data['latencies'])
            total = len(sorted_samples)
            per_request_stats[label] = {
                'count': total,
                'success': data['success'],
                'error': data['error'],
                'error_rate': round((data['error'] / total * 100) if total > 0 else 0, 2),
                'avg': round(sum(sorted_samples) / total if total > 0 else 0, 2),
                'min': min(sorted_samples) if sorted_samples else 0,
                'max': max(sorted_samples) if sorted_samples else 0,
                'p50': percentile(sorted_samples, 50),
                'p90': percentile(sorted_samples, 90),
                'p95': percentile(sorted_samples, 95),
                'p99': percentile(sorted_samples, 99),
                'response_codes': dict(data['response_codes'])
            }
            # Free the per-request latency list after computing stats
            data['latencies'] = []

        min_lat = self.min_latency if self.min_latency != float('inf') else 0

        return {
            'total_samples': self.total_samples,
            'success_count': self.success_count,
            'error_count': self.error_count,
            'error_rate': round((self.error_count / self.total_samples * 100), 2),
            'avg_latency': round(self.latency_sum / self.total_samples, 2),
            'min_latency': min_lat,
            'max_latency': self.max_latency,
            'p50': percentile(self.all_latencies, 50),
            'p90': percentile(self.all_latencies, 90),
            'p95': percentile(self.all_latencies, 95),
            'p99': percentile(self.all_latencies, 99),
            'throughput': round(throughput, 2),
            'container_count': container_count,
            'per_request': per_request_stats,
            'distribution': self.distribution,
            'error_breakdown': self.error_breakdown
        }


def generate_html_report(test_id, stats, test_config=None):
    """Generate a comprehensive HTML report."""
    if test_config is None:
        test_config = {}

    # Distribution data (already bucketed by StatsCollector)
    bucket_labels = ['0-100ms', '100-200ms', '200-300ms', '300-500ms', '500-1s', '1-2s', '2-5s', '5-10s', '>10s']
    distribution = stats.get('distribution', [0] * len(bucket_labels))

    # Generate per-request table rows
    request_rows = ""
    for label, data in sorted(stats['per_request'].items(), key=lambda x: x[1]['count'], reverse=True):
        error_class = 'error-high' if data['error_rate'] > 5 else ('error-medium' if data['error_rate'] > 1 else '')
        request_rows += f"""
        <tr class="{error_class}">
            <td class="label">{label}</td>
            <td>{data['count']:,}</td>
            <td>{data['success']:,}</td>
            <td>{data['error']:,}</td>
            <td>{data['error_rate']}%</td>
            <td>{data['avg']:.0f}</td>
            <td>{data['min']}</td>
            <td>{data['p50']:.0f}</td>
            <td>{data['p90']:.0f}</td>
            <td>{data['p95']:.0f}</td>
            <td>{data['p99']:.0f}</td>
            <td>{data['max']}</td>
        </tr>
        """

    # Generate error breakdown from pre-collected data
    error_breakdown = stats.get('error_breakdown', {})
    error_rows = ""
    for label, codes in sorted(error_breakdown.items()):
        for code, info in sorted(codes.items(), key=lambda x: x[1]['count'], reverse=True):
            sample_msg = info['sample_message']
            error_rows += f"""
            <tr>
                <td>{label}</td>
                <td>{code}</td>
                <td>{info['count']:,}</td>
                <td class="error-msg">{sample_msg}</td>
            </tr>
            """

    # Build regions display for header
    regions = test_config.get('regions', {})
    if regions:
        regions_html_items = ''.join(
            f"""<div class="config-item">
                    <div class="config-label">{region}</div>
                    <div class="config-value">{count} <span style="font-size:0.5em">containers</span></div>
                </div>"""
            for region, count in regions.items()
        )
        regions_section = f"""
            <div class="config-grid" style="margin-top:10px;padding-top:10px;border-top:1px solid rgba(255,255,255,0.2);justify-items:center;">
                <div class="config-item" style="grid-column: 1 / -1;text-align:center;">
                    <div class="config-label">Geographic Distribution</div>
                </div>
                {regions_html_items}
            </div>"""
    else:
        regions_section = ""

    html = f"""<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Load Test Report - {test_id}</title>
    <script src="https://cdn.jsdelivr.net/npm/chart.js"></script>
    <style>
        * {{
            margin: 0;
            padding: 0;
            box-sizing: border-box;
        }}
        body {{
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, sans-serif;
            background: #f5f5f5;
            color: #333;
            line-height: 1.6;
        }}
        .container {{
            max-width: 1400px;
            margin: 0 auto;
            padding: 20px;
        }}
        header {{
            background: linear-gradient(135deg, #667eea 0%, #764ba2 100%);
            color: white;
            padding: 30px;
            border-radius: 10px;
            margin-bottom: 30px;
        }}
        header h1 {{
            font-size: 2em;
            margin-bottom: 10px;
        }}
        header .meta {{
            opacity: 0.9;
            font-size: 0.95em;
            margin-bottom: 15px;
        }}
        header .config-grid {{
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(140px, 1fr));
            gap: 15px;
            margin-top: 15px;
            padding-top: 15px;
            border-top: 1px solid rgba(255,255,255,0.3);
        }}
        header .config-item {{
            text-align: center;
        }}
        header .config-item .config-label {{
            font-size: 0.75em;
            text-transform: uppercase;
            opacity: 0.8;
            margin-bottom: 4px;
        }}
        header .config-item .config-value {{
            font-size: 1.3em;
            font-weight: bold;
        }}
        .summary-grid {{
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(200px, 1fr));
            gap: 20px;
            margin-bottom: 30px;
        }}
        .summary-card {{
            background: white;
            border-radius: 10px;
            padding: 20px;
            box-shadow: 0 2px 10px rgba(0,0,0,0.1);
        }}
        .summary-card h3 {{
            font-size: 0.85em;
            color: #666;
            text-transform: uppercase;
            margin-bottom: 8px;
        }}
        .summary-card .value {{
            font-size: 2em;
            font-weight: bold;
            color: #333;
        }}
        .summary-card .unit {{
            font-size: 0.5em;
            color: #666;
        }}
        .summary-card.success .value {{ color: #27ae60; }}
        .summary-card.error .value {{ color: #e74c3c; }}
        .summary-card.warning .value {{ color: #f39c12; }}

        .section {{
            background: white;
            border-radius: 10px;
            padding: 25px;
            margin-bottom: 30px;
            box-shadow: 0 2px 10px rgba(0,0,0,0.1);
        }}
        .section h2 {{
            margin-bottom: 20px;
            padding-bottom: 10px;
            border-bottom: 2px solid #eee;
        }}

        table {{
            width: 100%;
            border-collapse: collapse;
            font-size: 0.9em;
        }}
        th, td {{
            padding: 12px 10px;
            text-align: right;
            border-bottom: 1px solid #eee;
        }}
        th {{
            background: #f8f9fa;
            font-weight: 600;
            text-transform: uppercase;
            font-size: 0.8em;
            color: #666;
        }}
        td.label {{
            text-align: left;
            font-weight: 500;
            max-width: 300px;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }}
        tr:hover {{
            background: #f8f9fa;
        }}
        tr.error-high {{
            background: #ffeaea;
        }}
        tr.error-medium {{
            background: #fff8e6;
        }}
        .error-msg {{
            text-align: left;
            font-size: 0.85em;
            color: #666;
            max-width: 300px;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }}

        .chart-container {{
            position: relative;
            height: 300px;
            margin: 20px 0;
        }}

        .percentiles {{
            display: grid;
            grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
            gap: 15px;
            margin-top: 20px;
        }}
        .percentile-card {{
            background: #f8f9fa;
            padding: 15px;
            border-radius: 8px;
            text-align: center;
        }}
        .percentile-card .label {{
            font-size: 0.85em;
            color: #666;
        }}
        .percentile-card .value {{
            font-size: 1.5em;
            font-weight: bold;
        }}

        footer {{
            text-align: center;
            padding: 20px;
            color: #666;
            font-size: 0.9em;
        }}
    </style>
</head>
<body>
    <div class="container">
        <header>
            <h1>Load Test Report</h1>
            <div class="meta">
                <strong>Test ID:</strong> {test_id} |
                <strong>Generated:</strong> {datetime.utcnow().strftime('%Y-%m-%d %H:%M:%S UTC')}
            </div>
            <div class="config-grid">
                <div class="config-item">
                    <div class="config-label">Containers</div>
                    <div class="config-value">{test_config.get('container_count', stats['container_count'])}</div>
                </div>
                <div class="config-item">
                    <div class="config-label">Threads / Container</div>
                    <div class="config-value">{test_config.get('threads_per_container', 'N/A') if test_config.get('threads_per_container') else 'N/A'}</div>
                </div>
                <div class="config-item">
                    <div class="config-label">Total Threads</div>
                    <div class="config-value">{test_config.get('total_threads', 'N/A') if test_config.get('total_threads') else 'N/A'}</div>
                </div>
                <div class="config-item">
                    <div class="config-label">Regions</div>
                    <div class="config-value">{len(regions) if regions else 1}</div>
                </div>
                <div class="config-item">
                    <div class="config-label">Ramp-up Time</div>
                    <div class="config-value">{test_config.get('rampup', 'N/A') if test_config.get('rampup') else 'N/A'}{'s' if test_config.get('rampup') else ''}</div>
                </div>
                <div class="config-item">
                    <div class="config-label">Test Duration</div>
                    <div class="config-value">{test_config.get('duration', 'N/A') if test_config.get('duration') else 'N/A'}{'s' if test_config.get('duration') else ''}</div>
                </div>
            </div>{regions_section}
        </header>

        <div class="summary-grid">
            <div class="summary-card">
                <h3>Total Requests</h3>
                <div class="value">{stats['total_samples']:,}</div>
            </div>
            <div class="summary-card success">
                <h3>Successful</h3>
                <div class="value">{stats['success_count']:,}</div>
            </div>
            <div class="summary-card {'error' if stats['error_rate'] > 5 else 'warning' if stats['error_rate'] > 1 else ''}">
                <h3>Failed</h3>
                <div class="value">{stats['error_count']:,} <span class="unit">({stats['error_rate']}%)</span></div>
            </div>
            <div class="summary-card">
                <h3>Throughput</h3>
                <div class="value">{stats['throughput']:.1f} <span class="unit">req/s</span></div>
            </div>
            <div class="summary-card">
                <h3>Avg Response Time</h3>
                <div class="value">{stats['avg_latency']:.0f} <span class="unit">ms</span></div>
            </div>
            <div class="summary-card">
                <h3>P95 Response Time</h3>
                <div class="value">{stats['p95']:.0f} <span class="unit">ms</span></div>
            </div>
        </div>

        <div class="section">
            <h2>Response Time Distribution</h2>
            <div class="chart-container">
                <canvas id="distributionChart"></canvas>
            </div>
            <div class="percentiles">
                <div class="percentile-card">
                    <div class="label">Min</div>
                    <div class="value">{stats['min_latency']}ms</div>
                </div>
                <div class="percentile-card">
                    <div class="label">P50 (Median)</div>
                    <div class="value">{stats['p50']:.0f}ms</div>
                </div>
                <div class="percentile-card">
                    <div class="label">P90</div>
                    <div class="value">{stats['p90']:.0f}ms</div>
                </div>
                <div class="percentile-card">
                    <div class="label">P95</div>
                    <div class="value">{stats['p95']:.0f}ms</div>
                </div>
                <div class="percentile-card">
                    <div class="label">P99</div>
                    <div class="value">{stats['p99']:.0f}ms</div>
                </div>
                <div class="percentile-card">
                    <div class="label">Max</div>
                    <div class="value">{stats['max_latency']}ms</div>
                </div>
            </div>
        </div>

        <div class="section">
            <h2>Request Breakdown</h2>
            <table>
                <thead>
                    <tr>
                        <th style="text-align:left">Request</th>
                        <th>Count</th>
                        <th>Success</th>
                        <th>Error</th>
                        <th>Error %</th>
                        <th>Avg (ms)</th>
                        <th>Min</th>
                        <th>P50</th>
                        <th>P90</th>
                        <th>P95</th>
                        <th>P99</th>
                        <th>Max</th>
                    </tr>
                </thead>
                <tbody>
                    {request_rows}
                </tbody>
            </table>
        </div>

        {'<div class="section"><h2>Error Breakdown</h2><table><thead><tr><th style="text-align:left">Request</th><th style="text-align:left">Response Code</th><th>Count</th><th style="text-align:left">Sample Message</th></tr></thead><tbody>' + error_rows + '</tbody></table></div>' if error_rows else ''}

        <footer>
            Generated by Distributed Load Test Infrastructure
        </footer>
    </div>

    <script>
        const ctx = document.getElementById('distributionChart').getContext('2d');
        new Chart(ctx, {{
            type: 'bar',
            data: {{
                labels: {json.dumps(bucket_labels)},
                datasets: [{{
                    label: 'Number of Requests',
                    data: {json.dumps(distribution)},
                    backgroundColor: 'rgba(102, 126, 234, 0.8)',
                    borderColor: 'rgba(102, 126, 234, 1)',
                    borderWidth: 1
                }}]
            }},
            options: {{
                responsive: true,
                maintainAspectRatio: false,
                plugins: {{
                    legend: {{
                        display: false
                    }}
                }},
                scales: {{
                    y: {{
                        beginAtZero: true,
                        title: {{
                            display: true,
                            text: 'Request Count'
                        }}
                    }},
                    x: {{
                        title: {{
                            display: true,
                            text: 'Response Time'
                        }}
                    }}
                }}
            }}
        }});
    </script>
</body>
</html>
"""
    return html
