from providers import isbn13, publication, recordings, textbook
from server import create_app


assert isbn13('0-306-40615-2') == '9780306406157'
assert isbn13('0-8044-2957-X') == '9780804429573'
assert isbn13('9780306406158') is None
assert isbn13('0-306-40615-3') is None

book = {'DOI': '10.1007/978-0-387-84858-7', 'type': 'book', 'title': ['The Elements of Statistical Learning'],
        'ISBN': ['9780387848570', '9780387848587'], 'isbn-type': [{'type': 'electronic', 'value': '9780387848587'}]}
print_copy = publication(book, '9780387848570')
digital = publication(book, None)
assert print_copy['isbn13'] == '9780387848570' and digital['isbn13'] == '9780387848587'
assert print_copy['providerId'] != digital['providerId']
assert publication(book, '9780387216065') is None
assert publication(dict(book, type='book-chapter'), None) is None

volume = dict(id=74, title='Calculus Volume 1', digital_isbn_13='978-1-947172-13-5',
              print_isbn_13='978-1-938168-02-4', meta=dict(locale='en', html_url='https://openstax.org/details/books/calculus-volume-1'))
assert textbook(volume, '9781947172142') is None
assert textbook(volume, '9781938168024')['isbn13'] == '9781938168024'
assert textbook(volume, None)['isbn13'] == '9781947172135'

work = dict(title='The Hobbit', id='the-hobbit', series=[dict(name='The Lord of the Rings', position='0.5')],
            recordings=[dict(id='full-cast', runtime_min=253, narrators=[dict(name='Full Cast')]),
                        dict(id='andy-serkis-2020', runtime_min=624, narrators=[dict(name='Andy Serkis')])])
first, second = recordings(work)
assert first['providerId'] != second['providerId']
assert second['narrators'] == ['Andy Serkis'] and second['duration'] == 37440
assert second['series'][0]['sequence'] == '0.5'
work['recordings'].reverse()
assert list(recordings(work, 'andy-serkis-2020')) == [second]
assert not list(recordings(work, 'removed-recording'))
assert not list(recordings(work, isbn='9780306406157'))

client = create_app(['crossref-books'], False).test_client()
assert client.get('/openstax/provider/info').status_code == 404
assert client.get('/crossref-books/search?query=Calculus&isbn=9780306406158').json == {'matches': []}
assert client.get('/crossref-books/book/not-a-doi%7C').status_code == 404
assert 'genres' not in client.get('/crossref-books/provider/info').json['supportedFields']
